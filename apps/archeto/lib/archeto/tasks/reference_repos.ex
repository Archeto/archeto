defmodule Archeto.Tasks.ReferenceRepos do
  @moduledoc """
  The `reference_repos` of a ticket (bd-6hu632,
  `docs/design/story-planning-support.md` §3): validation, and the entries a
  dispatch would mount once the ticket's epics are taken into account.

  Inheritance is computed at read, dispatch and review time by walking
  `:parent_of` edges upwards; nothing is copied to children. The entries of
  epic ancestors are merged by `repo` key, nearest first, and the ticket's own
  entries win. Two epics at the same distance that name one repo with different
  refs are ambiguous. Entries of non-epic ancestors are ignored, but the walk
  continues through them.
  """

  alias Archeto.Tasks.Dependency
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.IssueRepo
  alias Archeto.Worker.ReferenceMounts

  require Ash.Query

  @type entry :: %{
          repo: String.t(),
          ref: String.t(),
          source: :ticket | :epic,
          epic_id: String.t() | nil
        }

  # Bounds a walk over a `parent_of` graph that data could have made cyclic.
  @max_depth 32

  # ---- validation ----------------------------------------------------------

  @doc """
  Normalise `entries` (maps with string or atom keys) for `workspace_id` into
  `[%{"repo" => _, "ref" => _}]`, or `{:error, message}`.
  """
  @spec normalize(term(), String.t() | nil) :: {:ok, [map()]} | {:error, String.t()}
  def normalize(nil, _workspace_id), do: {:ok, []}

  def normalize(entries, workspace_id) when is_list(entries) do
    entries
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
      case normalize_entry(entry, workspace_id) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, acc |> Enum.reverse() |> Enum.uniq()}
      error -> error
    end
  end

  def normalize(_entries, _workspace_id), do: {:error, "must be a list of {repo, ref} entries"}

  defp normalize_entry(%{} = entry, workspace_id) do
    repo = fetch(entry, :repo)
    ref = fetch(entry, :ref)

    cond do
      not present?(repo) or not present?(ref) ->
        {:error, "each entry needs a non-empty \"repo\" and \"ref\""}

      not valid_ref?(ref) ->
        {:error, "#{inspect(ref)} is not a valid git ref"}

      true ->
        case IssueRepo.configured_key(workspace_id, repo) do
          nil -> {:error, unknown_repo_message(repo, workspace_id)}
          key -> {:ok, %{"repo" => key, "ref" => ref}}
        end
    end
  end

  defp normalize_entry(_entry, _workspace_id),
    do: {:error, "each entry must be a {repo, ref} map"}

  defp fetch(map, key), do: Map.get(map, Atom.to_string(key), Map.get(map, key))

  defp present?(value), do: is_binary(value) and value != ""

  defp unknown_repo_message(repo, workspace_id) do
    "#{inspect(repo)} is not a repo_paths key of the ticket's workspace " <>
      "(configured: #{Enum.join(IssueRepo.configured_repos(workspace_id), ", ")})"
  end

  @doc """
  Whether `ref` is a ref a ticket may name: a branch, tag or commit SHA written
  as git would accept it, with no leading `-`, no `..`, and no whitespace,
  control or revision-syntax characters.
  """
  @spec valid_ref?(term()) :: boolean()
  def valid_ref?(ref) when is_binary(ref) and byte_size(ref) in 1..255 do
    String.valid?(ref) and
      not String.starts_with?(ref, ["-", "/", "."]) and
      not String.ends_with?(ref, ["/", ".", ".lock"]) and
      not String.contains?(ref, ["..", "//", "@{", "/."]) and
      not String.contains?(ref, ".lock/") and
      ref != "@" and
      not Regex.match?(~r/[\x00-\x20\x7f~^:?*\[\\]|\p{Z}/u, ref)
  end

  def valid_ref?(_), do: false

  # ---- inheritance ---------------------------------------------------------

  @doc """
  Every ancestor of `issue` over `:parent_of` edges, nearest first, as
  `{distance, issue}`. Each ticket appears once, at its shortest distance.
  """
  @spec ancestors(Issue.t()) :: [{pos_integer(), Issue.t()}]
  def ancestors(%Issue{id: id}), do: walk([id], MapSet.new([id]), 1, [])

  defp walk([], _seen, _distance, acc), do: finish(acc)
  defp walk(_ids, _seen, distance, acc) when distance > @max_depth, do: finish(acc)

  defp walk(ids, seen, distance, acc) do
    parent_ids =
      Dependency
      |> Ash.Query.filter(type == :parent_of and to_issue_id in ^ids)
      |> Ash.read!()
      |> Enum.map(& &1.from_issue_id)
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(seen, &1))

    parents =
      case parent_ids do
        [] ->
          []

        _ ->
          Issue |> Ash.Query.filter(id in ^parent_ids) |> Ash.read!() |> Enum.sort_by(& &1.id)
      end

    walk(
      parent_ids,
      MapSet.union(seen, MapSet.new(parent_ids)),
      distance + 1,
      [Enum.map(parents, &{distance, &1}) | acc]
    )
  end

  defp finish(acc), do: acc |> Enum.reverse() |> Enum.concat()

  @doc """
  The entries a dispatch of `issue` would mount: its own, then those of its
  epic ancestors for repos it does not name, nearest first.
  `{:error, {:ambiguous_reference, repo, epic_ids}}` when two equally near epics
  disagree about a repo.
  """
  @spec effective(Issue.t()) ::
          {:ok, [entry()]} | {:error, {:ambiguous_reference, String.t(), [String.t()]}}
  def effective(%Issue{} = issue) do
    own =
      Enum.map(entries(issue), fn {repo, ref} ->
        %{repo: repo, ref: ref, source: :ticket, epic_id: nil}
      end)

    claimed = MapSet.new(own, & &1.repo)

    issue
    |> ancestors()
    |> Enum.filter(fn {_, ancestor} -> ancestor.issue_type == :epic end)
    |> Enum.chunk_by(&elem(&1, 0))
    |> Enum.reduce_while({:ok, own, claimed}, &merge_level/2)
    |> case do
      {:ok, entries, _claimed} -> {:ok, entries}
      {:error, _} = error -> error
    end
  end

  @doc """
  `effective/1` as the fields a single-ticket read carries:
  `effective_reference_repos`, and `reference_repos_error` when epics disagree
  (which a dispatch would refuse).
  """
  @spec payload(Issue.t()) :: map()
  def payload(%Issue{} = issue) do
    case effective(issue) do
      {:ok, entries} ->
        %{effective_reference_repos: Enum.map(entries, &%{&1 | source: to_string(&1.source)})}

      {:error, reason} ->
        %{
          effective_reference_repos: [],
          reference_repos_error: ReferenceMounts.error_message(reason)
        }
    end
  end

  defp merge_level(level, {:ok, acc, claimed}) do
    # repo => [{epic_id, refs}], one row per epic at this distance that names it.
    by_repo =
      level
      |> Enum.flat_map(fn {_, epic} ->
        epic
        |> entries()
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
        |> Enum.map(fn {repo, refs} -> {repo, epic.id, refs} end)
      end)
      |> Enum.reject(fn {repo, _, _} -> MapSet.member?(claimed, repo) end)
      |> Enum.group_by(&elem(&1, 0))

    by_repo
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce_while({:ok, acc, claimed}, fn {repo, rows}, {:ok, acc, claimed} ->
      if rows |> Enum.map(fn {_, _, refs} -> Enum.sort(refs) end) |> Enum.uniq() |> length() == 1 do
        {_, epic_id, refs} = hd(rows)

        added = Enum.map(refs, &%{repo: repo, ref: &1, source: :epic, epic_id: epic_id})
        {:cont, {:ok, acc ++ added, MapSet.put(claimed, repo)}}
      else
        {:halt, {:error, {:ambiguous_reference, repo, Enum.map(rows, &elem(&1, 1))}}}
      end
    end)
    |> case do
      {:ok, _, _} = ok -> {:cont, ok}
      error -> {:halt, error}
    end
  end

  # Rows written before validation, or by hand, are read leniently: an entry
  # without a repo and a ref is skipped.
  defp entries(%{reference_repos: list}) when is_list(list) do
    for %{} = entry <- list,
        repo = fetch(entry, :repo),
        ref = fetch(entry, :ref),
        present?(repo) and present?(ref),
        uniq: true,
        do: {repo, ref}
  end

  defp entries(_), do: []
end
