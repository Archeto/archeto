defmodule Archeto.Tasks.StoryContextUpdatesTest do
  @moduledoc """
  bd-2jtoqw (A3): the "story context update due" reminder
  (`docs/design/story-planning-support.md` §5) — what counts as a landing, the
  one derived attention item per epic, handling it, and auto-close.
  """
  use Archeto.DataCase, async: false

  import Archeto.LifecycleFixtures

  alias Archeto.Repo
  alias Archeto.Tasks.Attention
  alias Archeto.Tasks.AttentionSweep
  alias Archeto.Tasks.Dependency
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.StoryContextUpdate
  alias Archeto.Tasks.StoryContextUpdates
  alias Archeto.Tasks.Verification
  alias Archeto.Tasks.Workspace

  require Ash.Query

  setup do
    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "scu-#{System.unique_integer([:positive])}",
        prefix: "scu",
        config: %{"repo_paths" => %{"specs" => "/srv/nowhere/specs"}}
      })

    %{ws: ws}
  end

  @context %{"repo" => "specs", "ref" => "story/auth", "path" => "plans/auth"}

  defp issue!(ws, attrs \\ %{}) do
    Ash.create!(Issue, Map.merge(%{title: "t", workspace_id: ws.id}, attrs))
  end

  defp epic!(ws, attrs \\ %{}) do
    issue!(ws, Map.merge(%{issue_type: :epic, story_context: @context}, attrs))
  end

  defp parent!(parent, child) do
    Ash.create!(Dependency, %{type: :parent_of, from_issue_id: parent.id, to_issue_id: child.id})
  end

  defp child!(ws, epic, attrs \\ %{}) do
    child = issue!(ws, attrs)
    parent!(epic, child)
    child
  end

  defp close!(issue, args \\ %{}), do: Ash.update!(issue, args, action: :close)

  defp land!(issue, pr_ref) do
    issue
    |> put_state!(:merging, pr_ref: pr_ref)
    |> close!()
  end

  defp reload(issue), do: Ash.get!(Issue, issue.id)

  defp rows(epic) do
    StoryContextUpdate
    |> Ash.Query.filter(epic_id == ^epic.id)
    |> Ash.Query.sort(landed_at: :asc)
    |> Ash.read!()
  end

  defp landed(epic), do: Enum.map(rows(epic), & &1.child_id)

  defp attention(epic), do: Attention.current(reload(epic))

  defp story_items(ws, epic) do
    [workspace_id: ws.id]
    |> Attention.items()
    |> Enum.filter(&(&1.ticket_id == epic.id))
  end

  describe "two children landing at the same moment" do
    # The committing-connections twin, for Postgres, is
    # `Archeto.Tasks.StoryContextUpdatesRaceTest`.
    test "lose neither", %{ws: ws} do
      epic = epic!(ws)
      children = for _ <- 1..2, do: ws |> child!(epic) |> put_state!(:active)

      children
      |> Enum.map(fn child -> Task.async(fn -> close!(child) end) end)
      |> Task.await_many(30_000)

      assert Enum.sort(landed(epic)) == Enum.sort(Enum.map(children, & &1.id))
      assert reload(epic).story_context_due =~ "2 children landed"
    end
  end

  describe "the reminder item" do
    for state <- [:backlog, :queued, :active] do
      test "three children landing on an epic in #{state} give one item naming all three",
           %{ws: ws} do
        epic = ws |> epic!() |> put_state!(unquote(state))
        a = child!(ws, epic)
        b = child!(ws, epic)
        c = child!(ws, epic)

        land!(a, "#10")
        land!(b, "octo/app#11")
        land!(c, "https://github.com/octo/app/pull/12")

        assert [%{attention: item}] = story_items(ws, epic)

        assert %{
                 cause: :story_context_update_due,
                 owner: :coordinator,
                 waiting_on: :story_context_update,
                 since: nil
               } = item

        assert item.reason ==
                 "3 children landed since the story folder was last updated: " <>
                   "#{a.id} (#10), #{b.id} (#11), #{c.id} (#12)"

        assert reload(epic).story_context_due == item.reason
        assert reload(epic).state == unquote(state)
      end
    end

    test "one child, without a PR, is singular and unnumbered", %{ws: ws} do
      epic = epic!(ws)
      a = child!(ws, epic)
      close!(a)

      assert attention(epic).reason ==
               "1 child landed since the story folder was last updated: #{a.id}"
    end

    test "names at most ten children", %{ws: ws} do
      epic = epic!(ws)
      children = for _ <- 1..12, do: child!(ws, epic)
      Enum.each(children, &close!/1)

      reason = attention(epic).reason
      assert reason =~ "12 children landed"
      assert reason =~ Enum.at(children, 9).id
      refute reason =~ Enum.at(children, 10).id
      assert String.ends_with?(reason, " and 2 more")
    end

    test "an epic without a story_context has none, and records nothing", %{ws: ws} do
      epic = issue!(ws, %{issue_type: :epic})
      a = child!(ws, epic)
      close!(a)

      assert rows(epic) == []
      assert attention(epic) == nil
      assert reload(epic).story_context_due == nil
    end

    test "is gone while the epic is closed and back when it is reopened", %{ws: ws} do
      epic = epic!(ws)
      close!(child!(ws, epic))
      epic |> reload() |> close!()
      assert attention(epic) == nil

      epic |> reload() |> Ash.update!(%{}, action: :reopen)
      assert attention(epic).cause == :story_context_update_due
    end

    test "survives every transition of the epic", %{ws: ws} do
      epic = epic!(ws)
      close!(child!(ws, epic))

      for state <- [:queued, :active, :merging, :active, :backlog] do
        epic |> reload() |> put_state!(state)
        assert reload(epic).story_context_due, "after moving to #{state}"
        assert length(StoryContextUpdates.open_rows(reload(epic))) == 1

        # A Merging ticket with no Watchdog is a blocked merge, which comes first.
        expected = if state == :merging, do: :merge_blocked, else: :story_context_update_due
        assert attention(epic).cause == expected, "after moving to #{state}"
      end
    end

    test "gives way to a stored cause and comes back after it", %{ws: ws} do
      epic = ws |> epic!() |> put_state!(:active)
      close!(child!(ws, epic))

      {:ok, _} = Attention.raise_cause(epic.id, :merge_blocked, "blocked")
      assert attention(epic).cause == :merge_blocked

      {:ok, _} = Attention.clear(epic.id, :test)
      assert attention(epic).cause == :story_context_update_due
    end

    test "goes away with the story_context, and a new binding starts fresh", %{ws: ws} do
      epic = epic!(ws)
      close!(child!(ws, epic))

      Ash.update!(reload(epic), %{story_context: nil})
      assert attention(epic) == nil

      Ash.update!(reload(epic), %{story_context: @context})
      assert attention(epic) == nil
      assert StoryContextUpdates.open_rows(reload(epic)) == []

      b = child!(ws, epic)
      close!(b)
      assert [%{child_id: id}] = StoryContextUpdates.open_rows(reload(epic))
      assert id == b.id
      assert attention(epic).reason =~ "1 child landed"
    end

    test "goes to the operator after the limit, and a later landing does not restart the clock",
         %{ws: ws} do
      epic = epic!(ws)
      close!(child!(ws, epic))
      t0 = DateTime.utc_now()

      %{promoted: [], seen: seen} = AttentionSweep.run(workspace_id: ws.id, now: t0)

      close!(child!(ws, epic))
      later = DateTime.add(t0, 5 * 3600, :second)

      %{promoted: promoted} = AttentionSweep.run(workspace_id: ws.id, now: later, seen: seen)
      assert epic.id in promoted
      assert attention(epic).owner == :operator
      assert attention(epic).reason =~ "2 children landed"
    end

    test "clearing the inbox does not clear it", %{ws: ws} do
      epic = epic!(ws)
      close!(child!(ws, epic))
      scope = %Archeto.MCP.Scope{tier: :coordinator, workspace_id: ws.id, can_dispatch: true}

      {:ok, _} =
        Archeto.MCP.Catalog.call(scope, "coordinator_inbox_clear", %{"task_id" => epic.id})

      assert {:ok, %{attention: items}} =
               Archeto.MCP.Catalog.call(scope, "coordinator_inbox", %{})

      assert Enum.any?(items, &(&1.ticket_id == epic.id))
    end
  end

  describe "what counts as a landing" do
    test "verifying is one, and verifying -> closed adds nothing", %{ws: ws} do
      epic = epic!(ws)
      a = child!(ws, epic, %{verify_after_deploy: true})

      a = put_state!(a, :verifying)
      assert landed(epic) == [a.id]

      close!(a)
      assert landed(epic) == [a.id]
    end

    test "landing again after a failed verification is a new one", %{ws: ws} do
      epic = epic!(ws)
      a = child!(ws, epic, %{verify_after_deploy: true})

      a = put_state!(a, :verifying)
      a |> Ash.update!(%{}, action: :reopen) |> put_state!(:verifying)

      assert landed(epic) == [a.id, a.id]
      assert attention(epic).reason =~ "1 child landed"
    end

    test "wont_do and duplicate closes are not", %{ws: ws} do
      epic = epic!(ws)

      for reason <- [:wont_do, :duplicate] do
        ws |> child!(epic) |> close!(%{close_reason: reason})
      end

      assert rows(epic) == []
      assert attention(epic) == nil
    end

    test "a child epic is not", %{ws: ws} do
      epic = epic!(ws)
      close!(child!(ws, epic, %{issue_type: :epic}))
      assert rows(epic) == []
    end

    test "a landing before the story_context was bound, or before the edge, is not", %{ws: ws} do
      epic = issue!(ws, %{issue_type: :epic})
      a = close!(child!(ws, epic))

      orphan = close!(issue!(ws))

      Ash.update!(epic, %{story_context: @context})
      parent!(epic, orphan)

      StoryContextUpdates.reconcile()

      assert rows(epic) == []
      assert a.state == :closed
    end

    test "goes to the nearest epic with a story context", %{ws: ws} do
      outer = epic!(ws)
      inner = child!(ws, outer, %{issue_type: :epic, story_context: @context})
      plain = child!(ws, inner, %{issue_type: :epic})
      close!(child!(ws, plain))

      assert length(rows(inner)) == 1
      assert rows(outer) == []
    end

    test "two equally near epics both get one", %{ws: ws} do
      a = epic!(ws)
      b = epic!(ws)
      child = child!(ws, a)
      parent!(b, child)
      close!(child)

      assert landed(a) == [child.id]
      assert landed(b) == [child.id]
    end

    test "the merge paths' finalize and a manual close are each recorded once", %{ws: ws} do
      epic = epic!(ws)
      merged = ws |> child!(epic) |> put_state!(:merging, pr_ref: "#7")
      parked = ws |> child!(epic, %{verify_after_deploy: true}) |> put_state!(:merging)
      direct = ws |> child!(epic) |> put_state!(:active)
      manual = child!(ws, epic)

      {:ok, :closed, _} = Verification.finalize_merged(merged)
      {:ok, :awaiting_verification, _} = Verification.finalize_merged(parked)
      {:ok, :closed, _} = Verification.finalize_merged(direct)
      close!(manual)

      # A second finalize of a merged ticket, and every sweep, add nothing.
      _ = Verification.finalize_merged(reload(merged))
      StoryContextUpdates.reconcile()

      assert Enum.sort(landed(epic)) ==
               Enum.sort([merged.id, parked.id, direct.id, manual.id])
    end

    test "a landing whose hook never ran is added by the next sweep", %{ws: ws} do
      epic = epic!(ws)
      a = child!(ws, epic)

      # A state write around Ash: the transition log has it, no hook ran. The
      # log copies `updated_at`, so stamp it as Ash does, to the microsecond:
      # SQLite's own clock stops at the millisecond, which can put the close
      # before the `parent_of` edge made just above.
      now = NaiveDateTime.to_iso8601(NaiveDateTime.utc_now())

      Repo.query!(
        "UPDATE issues SET state = 'closed', close_reason = 'completed', " <>
          "updated_at = '#{now}' WHERE id = '#{a.id}'"
      )

      assert rows(epic) == []

      AttentionSweep.run(workspace_id: ws.id)

      assert landed(epic) == [a.id]
      assert attention(epic).cause == :story_context_update_due

      AttentionSweep.run(workspace_id: ws.id)
      assert landed(epic) == [a.id]
    end
  end

  describe "mark_handled/3" do
    setup %{ws: ws} do
      epic = epic!(ws)
      a = child!(ws, epic)
      b = child!(ws, epic)
      close!(a)
      close!(b)
      %{epic: epic, a: a, b: b}
    end

    test "handles some children and says what is still open", ctx do
      %{epic: epic, a: a, b: b} = ctx

      assert {:ok, result} =
               StoryContextUpdates.mark_handled(epic.id, {:children, [a.id]},
                 by: "coordinator",
                 note: "updated plan"
               )

      assert Enum.map(result.handled, & &1.child_id) == [a.id]
      assert Enum.map(result.open, & &1.child_id) == [b.id]
      assert attention(epic).reason =~ "1 child landed"

      assert %{handled_by: "coordinator", note: "updated plan", handled_at: %DateTime{}} =
               Enum.find(rows(epic), &(&1.child_id == a.id))
    end

    test "handles all, clearing the item", %{epic: epic, a: a, b: b} do
      assert {:ok, result} = StoryContextUpdates.mark_handled(epic.id, :all)
      assert Enum.map(result.handled, & &1.child_id) == [a.id, b.id]
      assert result.open == []
      assert reload(epic).story_context_due == nil
      assert attention(epic) == nil
    end

    test "rejects a child without an open row, and marks nothing", %{epic: epic, a: a, b: b} do
      assert {:error, {:no_open_row, ["bd-nope"], open}} =
               StoryContextUpdates.mark_handled(epic.id, {:children, [a.id, "bd-nope"]})

      assert Enum.sort(open) == Enum.sort([a.id, b.id])
      assert length(StoryContextUpdates.open_rows(reload(epic))) == 2

      assert StoryContextUpdates.describe_error({:no_open_row, ["bd-nope"], open}) =~ a.id
    end

    test "rejects a ticket that is no epic with a story context", %{ws: ws} do
      assert {:error, :not_found} = StoryContextUpdates.mark_handled("bd-none", :all)

      assert {:error, :no_story_context} =
               StoryContextUpdates.mark_handled(issue!(ws).id, :all)
    end

    test "clears a hand-off made for this cause, once nothing is open", %{epic: epic, a: a} do
      {:ok, _} = Attention.hand_off(epic.id, :operator, "please look")
      assert attention(epic).owner == :operator

      {:ok, _} = StoryContextUpdates.mark_handled(epic.id, {:children, [a.id]})
      assert attention(epic).owner == :operator

      {:ok, _} = StoryContextUpdates.mark_handled(epic.id, :all)
      assert reload(epic).attention_owner == nil

      close!(child!(%Workspace{id: epic.workspace_id}, epic))
      assert attention(epic).owner == :coordinator
    end
  end

  describe "auto_close" do
    test "waits for the open rows and closes once they are handled", %{ws: ws} do
      epic = epic!(ws, %{auto_close: true})
      a = child!(ws, epic)
      b = child!(ws, epic)

      close!(a)
      close!(b)

      assert reload(epic).state == :backlog

      {:ok, _} = StoryContextUpdates.mark_handled(epic.id, {:children, [a.id]})
      assert reload(epic).state == :backlog

      {:ok, _} = StoryContextUpdates.mark_handled(epic.id, {:children, [b.id]})
      assert reload(epic).state == :closed
    end

    test "waits for a grandchild's row under a nested auto_close epic", %{ws: ws} do
      outer = epic!(ws, %{auto_close: true})
      inner = child!(ws, outer, %{issue_type: :epic, auto_close: true})
      close!(child!(ws, inner))

      assert reload(inner).state == :closed
      assert reload(outer).state == :backlog

      {:ok, _} = StoryContextUpdates.mark_handled(outer.id, :all)
      assert reload(outer).state == :closed
    end

    test "closes at once when the last child was not completed and nothing is open",
         %{ws: ws} do
      epic = epic!(ws, %{auto_close: true})
      ws |> child!(epic) |> close!(%{close_reason: :wont_do})
      assert reload(epic).state == :closed
    end

    test "an epic without a story_context closes with its last child", %{ws: ws} do
      epic = issue!(ws, %{issue_type: :epic, auto_close: true})
      close!(child!(ws, epic))
      assert reload(epic).state == :closed
    end
  end
end
