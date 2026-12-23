defmodule Archeto.Tasks.StoryContextUpdates do
  @moduledoc """
  "Story context update due" (bd-2jtoqw,
  `docs/design/story-planning-support.md` §5): the landings under an epic with
  a `story_context`, and the one sentence on the epic's row that its derived
  attention item reads (`Archeto.Tasks.Lifecycle.Attention`).

  ## What counts as a landing

  A transition into `:verifying`, or into `:closed` with reason `:completed`,
  from a state that is neither. It is read from the ticket's transition log, so
  its time identifies it: the hook that runs after a close or a park
  (`record_landing/1`) and the sweep that adds what a crash left out
  (`reconcile/0`) cannot record one twice. An epic's own landing does not
  count, nor does one before the story context was bound or before the
  `parent_of` link to the epic existed.

  The row goes to the nearest epic with a story context; two equally near ones
  both get it.

  ## Concurrency

  Rows and sentence are written together under one writer lock per epic, so two
  children landing at once lose neither.
  """

  alias Archeto.Params
  alias Archeto.Repo
  alias Archeto.Repo.WriterLock
  alias Archeto.Tasks.Dependency
  alias Archeto.Tasks.IdChunks
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.StoryContext
  alias Archeto.Tasks.StoryContextUpdate
  alias Archeto.Tasks.TicketTransition

  require Ash.Query
  require Logger

  # How many children the sentence names.
  @listed 10

  # Bounds a walk over a `parent_of` graph that data could have made cyclic.
  @max_depth 32

  # `{:rows, ids}` names rows by their own ids, for an epic pair Done (bd-3u5jb2);
  # no caller's arguments produce it.
  @type selection :: :all | {:children, [String.t()]} | {:rows, [String.t()]}

  # ---- recording -----------------------------------------------------------

  @doc """
  Record the landings of `child_id` that are not recorded yet. Never raises: a
  close must not fail on its reminder, and the sweep adds what this missed.
  """
  @spec record_landing(String.t()) :: :ok
  def record_landing(child_id) when is_binary(child_id) do
    case story_epics() do
      epics when map_size(epics) == 0 -> :ok
      epics -> record([child_id], epics, &parent_edges/1)
    end
  rescue
    e ->
      Logger.warning(
        "StoryContextUpdates: could not record the landing of #{child_id}: " <>
          Exception.message(e)
      )
  end

  @doc """
  Compare the transition log with the table and add the landings no hook
  recorded. Never raises.
  """
  @spec reconcile() :: :ok
  def reconcile do
    case story_epics() do
      epics when map_size(epics) == 0 ->
        :ok

      epics ->
        edges = all_parent_edges()
        children = Enum.group_by(edges, & &1.from_issue_id, & &1.to_issue_id)
        parents = Enum.group_by(edges, & &1.to_issue_id)

        epics
        |> Map.keys()
        |> descendants(children)
        |> record(epics, fn ids -> Enum.flat_map(ids, &Map.get(parents, &1, [])) end)
    end
  rescue
    e ->
      Logger.warning("StoryContextUpdates: reconcile failed: #{Exception.message(e)}")
  end

  # Every epic that has a story context, by id.
  defp story_epics do
    Issue
    |> Ash.Query.filter(issue_type == :epic and not is_nil(story_context))
    |> Ash.read!()
    |> Enum.filter(&StoryContext.of_epic/1)
    |> Map.new(&{&1.id, &1})
  end

  defp parent_edges(ids) do
    Dependency
    |> Ash.Query.filter(type == :parent_of and to_issue_id in ^ids)
    |> Ash.read!()
  end

  defp all_parent_edges do
    Dependency
    |> Ash.Query.filter(type == :parent_of)
    |> Ash.read!()
  end

  # Every ticket under `roots`, `children` being `parent_id => [child_id]`.
  # `seen` is a plain map used as a set: a `MapSet` accumulator trips
  # dialyzer's `call_without_opaque`.
  defp descendants(roots, children) do
    walk_down(roots, children, %{}, 0)
  end

  defp walk_down([], _children, seen, _depth), do: Map.keys(seen)
  defp walk_down(_ids, _children, seen, depth) when depth > @max_depth, do: Map.keys(seen)

  defp walk_down(ids, children, seen, depth) do
    next =
      ids
      |> Enum.flat_map(&Map.get(children, &1, []))
      |> Enum.uniq()
      |> Enum.reject(&is_map_key(seen, &1))

    walk_down(next, children, Map.merge(seen, Map.from_keys(next, true)), depth + 1)
  end

  # Record what is missing for `child_ids`. `edges_of` maps ticket ids to the
  # `parent_of` edges that point at them.
  defp record(child_ids, epics, edges_of) do
    landings = landings(child_ids)

    expected =
      landings
      |> Map.keys()
      |> children_by_id()
      |> Enum.flat_map(fn child ->
        child
        |> targets(epics, edges_of)
        |> Enum.flat_map(fn {epic_id, from} ->
          for at <- Map.fetch!(landings, child.id), DateTime.compare(at, from) != :lt do
            %{
              epic_id: epic_id,
              child_id: child.id,
              child_title: child.title,
              pr_ref: child.pr_ref,
              landed_at: at
            }
          end
        end)
      end)

    expected
    |> Enum.group_by(& &1.epic_id)
    |> Enum.sort()
    |> Enum.each(fn {epic_id, rows} -> add(epic_id, rows) end)
  end

  # `child_id => [landed_at]`.
  defp landings(child_ids) do
    child_ids
    |> IdChunks.flat_map(fn ids ->
      TicketTransition
      |> Ash.Query.filter(ticket_id in ^ids and to_state in [:verifying, :closed])
      |> Ash.read!()
    end)
    |> Enum.sort_by(& &1.at, DateTime)
    |> Enum.filter(&landing?/1)
    |> Enum.group_by(& &1.ticket_id, & &1.at)
  end

  defp landing?(%{from_state: from}) when from in [:verifying, :closed], do: false
  defp landing?(%{to_state: :verifying}), do: true
  defp landing?(%{to_state: :closed, close_reason: :completed}), do: true
  defp landing?(_), do: false

  # The landed tickets that can count: an epic's own landing does not.
  defp children_by_id(ids) do
    IdChunks.flat_map(ids, fn ids ->
      Issue |> Ash.Query.filter(id in ^ids and issue_type != :epic) |> Ash.read!()
    end)
  end

  # The nearest epics with a story context above `child`, each with the time
  # from which a landing counts: when the folder was bound, or when the chain
  # of `parent_of` links to it was complete, whichever is later.
  defp targets(child, epics, edges_of) do
    nearest(%{child.id => nil}, MapSet.new([child.id]), epics, edges_of, 1)
  end

  defp nearest(_frontier, _seen, _epics, _edges_of, depth) when depth > @max_depth, do: []

  defp nearest(frontier, seen, epics, edges_of, depth) do
    next =
      frontier
      |> Map.keys()
      |> edges_of.()
      |> Enum.reject(&MapSet.member?(seen, &1.from_issue_id))
      |> Enum.reduce(%{}, fn edge, acc ->
        linked_at = later(Map.fetch!(frontier, edge.to_issue_id), edge.created_at)
        Map.update(acc, edge.from_issue_id, linked_at, &earlier(&1, linked_at))
      end)

    found =
      for {id, linked_at} <- next, epic = epics[id] do
        {id, later(linked_at, bound_at(epic))}
      end

    cond do
      found != [] ->
        found

      next == %{} ->
        []

      true ->
        seen = MapSet.union(seen, MapSet.new(Map.keys(next)))
        nearest(next, seen, epics, edges_of, depth + 1)
    end
  end

  defp later(nil, b), do: b
  defp later(a, b), do: Enum.max([a, b], DateTime)

  defp earlier(a, b), do: Enum.min([a, b], DateTime)

  defp bound_at(%Issue{story_context: context, created_at: created_at}) do
    with iso when is_binary(iso) <- context["bound_at"],
         {:ok, at, _} <- DateTime.from_iso8601(iso) do
      at
    else
      _ -> created_at
    end
  end

  defp add(epic_id, rows) do
    # Outside the lock first: a sweep finds nothing to add almost every time,
    # and must not take the writer lock to learn that.
    if missing(epic_id, rows) != [] do
      locked!(epic_id, fn ->
        epic_id
        |> missing(rows)
        |> Enum.each(&Ash.create!(StoryContextUpdate, &1, action: :record))

        refresh!(epic_id)
      end)
    end

    :ok
  end

  defp missing(epic_id, rows) do
    child_ids = rows |> Enum.map(& &1.child_id) |> Enum.uniq()

    recorded =
      child_ids
      |> IdChunks.flat_map(fn ids ->
        StoryContextUpdate
        |> Ash.Query.filter(epic_id == ^epic_id and child_id in ^ids)
        |> Ash.read!()
      end)
      |> MapSet.new(&key/1)

    rows |> Enum.reject(&MapSet.member?(recorded, key(&1))) |> Enum.uniq_by(&key/1)
  end

  defp key(%{child_id: child_id, landed_at: at}),
    do: {child_id, DateTime.to_unix(at, :microsecond)}

  defp locked!(epic_id, fun) do
    case WriterLock.transaction({"story_context", epic_id}, fun) do
      {:ok, value} -> value
      {:error, reason} -> raise "story context update of #{epic_id} failed: #{inspect(reason)}"
    end
  end

  # Rebuild the epic's sentence from its open rows. Only under the epic's lock.
  defp refresh!(epic_id) do
    epic = Ash.get!(Issue, epic_id)
    due = sentence(open_rows(epic))

    if due != epic.story_context_due do
      Ash.update!(epic, %{story_context_due: due}, action: :record_story_context_due)
    end

    :ok
  end

  defp sentence([]), do: nil

  defp sentence(rows) do
    children = rows |> Enum.map(&{&1.child_id, &1.pr_ref}) |> Enum.uniq_by(&elem(&1, 0))
    count = length(children)
    listed = children |> Enum.take(@listed) |> Enum.map_join(", ", &label/1)
    more = if count > @listed, do: " and #{count - @listed} more", else: ""
    noun = if count == 1, do: "child", else: "children"

    "#{count} #{noun} landed since the story folder was last updated: #{listed}#{more}"
  end

  defp label({child_id, pr_ref}) do
    case pr_number(pr_ref) do
      nil -> child_id
      number -> "#{child_id} (#{number})"
    end
  end

  # `#12`, `owner/repo#12`, `group/project!12`, `12` or a PR/MR URL. A `direct`
  # merge's ref carries no number.
  defp pr_number(ref) when is_binary(ref) do
    cond do
      match = Regex.run(~r/([#!])([0-9]+)\z/, ref) ->
        [_, sigil, number] = match
        sigil <> number

      match = Regex.run(~r{\A(?:[0-9]+|https?://.*/(?:pull|merge_requests)/[0-9]+)\z}, ref) ->
        "#" <> (match |> hd() |> String.split("/") |> List.last())

      true ->
        nil
    end
  end

  defp pr_number(_), do: nil

  # ---- reading -------------------------------------------------------------

  @doc """
  The open rows of `epic`, oldest landing first: not handled, and landed since
  its story context was bound. None for an epic without a story context.
  """
  @spec open_rows(Issue.t()) :: [StoryContextUpdate.t()]
  def open_rows(%Issue{} = epic) do
    if StoryContext.of_epic(epic) do
      from = bound_at(epic)

      StoryContextUpdate
      |> Ash.Query.filter(epic_id == ^epic.id and is_nil(handled_at) and landed_at >= ^from)
      |> Ash.Query.sort(landed_at: :asc, id: :asc)
      |> Ash.read!()
    else
      []
    end
  end

  @doc "A row as the MCP, CLI, REST and dashboard surfaces show it."
  @spec payload(StoryContextUpdate.t()) :: map()
  def payload(%StoryContextUpdate{} = row) do
    %{
      child_id: row.child_id,
      child_title: row.child_title,
      pr_ref: row.pr_ref,
      landed_at: DateTime.to_iso8601(row.landed_at)
    }
  end

  @doc """
  Whether `epic`'s auto-close has to wait: it has a story context and a
  landing nobody has handled. Landings not recorded yet are recorded first.
  """
  @spec holding_auto_close?(Issue.t()) :: boolean()
  def holding_auto_close?(%Issue{} = epic) do
    if StoryContext.of_epic(epic) do
      edges = all_parent_edges()
      children = Enum.group_by(edges, & &1.from_issue_id, & &1.to_issue_id)
      record(descendants([epic.id], children), story_epics(), &parent_edges/1)
      open_rows(epic) != []
    else
      false
    end
  end

  # ---- handling ------------------------------------------------------------

  @doc """
  The `t:selection/0` a caller's arguments name: `children` (ids) or
  `all: true`, exactly one of them. String-keyed, as MCP and REST pass them.
  """
  @spec selection(map()) :: {:ok, selection()} | {:error, {:invalid, String.t()}}
  def selection(args) when is_map(args) do
    with {:ok, all?} <- Params.fetch_bool(args, "all", false),
         {:ok, children} <- named_children(args) do
      case {all?, children} do
        {true, nil} -> {:ok, :all}
        {false, [_ | _]} -> {:ok, {:children, children}}
        _ -> {:error, {:invalid, "pass either `children` (ticket ids) or `all: true`"}}
      end
    end
  end

  defp named_children(args) do
    case Map.get(args, "children") do
      nil ->
        {:ok, nil}

      ids ->
        if is_list(ids) and Enum.all?(ids, &is_binary/1),
          do: {:ok, ids},
          else: {:error, {:invalid, "`children` must be an array of ticket ids"}}
    end
  end

  @doc "The fields a single-ticket read adds for a ticket with its own story context."
  @spec read_fields(Issue.t()) :: map()
  def read_fields(%Issue{story_context: nil}), do: %{}

  def read_fields(%Issue{} = issue) do
    %{
      story_context_due: issue.story_context_due,
      story_context_updates: Enum.map(open_rows(issue), &payload/1)
    }
  end

  @doc """
  Mark the open rows of `epic_id` handled — `:all` of them, or those of the
  `{:children, ids}` named — and close the epic if that was all its
  `auto_close` waited for. Returns `%{epic_id:, handled: rows, open: rows}`, so
  a landing that arrived since the caller last looked is in the answer.
  `opts`: `:by`, `:note`.
  """
  @spec mark_handled(String.t(), selection(), keyword()) ::
          {:ok, %{epic_id: String.t(), handled: [map()], open: [map()]}} | {:error, term()}
  def mark_handled(epic_id, selection, opts \\ []) when is_binary(epic_id) do
    with {:ok, epic} <- fetch_story_epic(epic_id),
         {:ok, result} <- handle(epic, selection, opts) do
      if result.open == [], do: Issue.maybe_auto_close(Ash.get!(Issue, epic.id))
      {:ok, result}
    end
  end

  defp fetch_story_epic(epic_id) do
    case Ash.get(Issue, epic_id) do
      {:ok, %Issue{} = epic} ->
        if StoryContext.of_epic(epic), do: {:ok, epic}, else: {:error, :no_story_context}

      _ ->
        {:error, :not_found}
    end
  end

  defp handle(epic, selection, opts) do
    WriterLock.transaction({"story_context", epic.id}, fn ->
      case select(open_rows(epic), selection) do
        {:ok, chosen} ->
          now = DateTime.utc_now()

          handled =
            Enum.map(chosen, fn row ->
              row
              |> Ash.update!(
                %{handled_at: now, handled_by: opts[:by], note: opts[:note]},
                action: :handle
              )
              |> payload()
            end)

          refresh!(epic.id)

          %{
            epic_id: epic.id,
            handled: handled,
            open: Enum.map(open_rows(Ash.get!(Issue, epic.id)), &payload/1)
          }

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
  end

  defp select(open, :all), do: {:ok, open}

  defp select(open, {:rows, ids}), do: {:ok, Enum.filter(open, &(&1.id in ids))}

  defp select(_open, {:children, []}), do: {:error, :nothing_selected}

  defp select(open, {:children, ids}) do
    open_ids = open |> Enum.map(& &1.child_id) |> Enum.uniq()

    case Enum.uniq(ids) -- open_ids do
      [] -> {:ok, Enum.filter(open, &(&1.child_id in ids))}
      unknown -> {:error, {:no_open_row, unknown, open_ids}}
    end
  end

  @doc "A sentence for a `mark_handled/3` error."
  @spec describe_error(term()) :: String.t()
  def describe_error(:not_found), do: "no such ticket"
  def describe_error(:no_story_context), do: "the ticket is not an epic with a story_context"
  def describe_error(:nothing_selected), do: "name the children to mark handled, or all of them"

  def describe_error({:no_open_row, ids, open}) do
    "no open story update for #{Enum.join(ids, ", ")} (open: " <>
      if(open == [], do: "none", else: Enum.join(open, ", ")) <> ")"
  end

  def describe_error(other), do: inspect(other)
end
