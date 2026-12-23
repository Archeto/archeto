defmodule Archeto.MCP.StoryContextToolsTest do
  @moduledoc """
  bd-2jtoqw (A3): `story_context` over MCP, and `story_context_updated`
  (`docs/design/story-planning-support.md` §3.5 and §5.5).
  """
  use Archeto.DataCase, async: false

  alias Archeto.MCP.Catalog
  alias Archeto.MCP.RefinePolicy
  alias Archeto.MCP.Scope
  alias Archeto.Tasks.Dependency
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.Workspace

  setup do
    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "sct-#{System.unique_integer([:positive])}",
        prefix: "sct",
        config: %{"repo_paths" => %{"specs" => "/srv/nowhere/specs"}}
      })

    %{ws: ws, coordinator: %Scope{tier: :coordinator, workspace_id: ws.id, can_dispatch: true}}
  end

  @context %{"repo" => "specs", "ref" => "story/auth", "path" => "plans/auth"}

  defp issue!(ws, attrs \\ %{}) do
    Ash.create!(Issue, Map.merge(%{title: "t", workspace_id: ws.id}, attrs))
  end

  defp child!(ws, epic) do
    child = issue!(ws)
    Ash.create!(Dependency, %{type: :parent_of, from_issue_id: epic.id, to_issue_id: child.id})
    child
  end

  defp landed_epic!(ws) do
    epic = issue!(ws, %{issue_type: :epic, story_context: @context})
    a = child!(ws, epic)
    b = child!(ws, epic)
    Enum.each([a, b], &Ash.update!(&1, %{}, action: :close))
    {epic, a, b}
  end

  defp call(scope, tool, args), do: Catalog.call(scope, tool, args)

  describe "story_context on ticket_create / ticket_update / ticket_show" do
    test "a coordinator sets, reads and clears it", %{ws: ws, coordinator: c} do
      assert {:ok, %{id: id} = created} =
               call(c, "ticket_create", %{
                 "title" => "story",
                 "issue_type" => "epic",
                 "story_context" => @context,
                 "no_lint" => true
               })

      assert %{"path" => "plans/auth", "bound_at" => _} = created.story_context

      child = child!(ws, Ash.get!(Issue, id))

      assert {:ok, shown} = call(c, "ticket_show", %{"id" => child.id})
      assert shown.story_context == nil
      assert %{repo: "specs", ref: "story/auth", epic_ids: [^id]} = shown.effective_story_context

      assert {:ok, updated} =
               call(c, "ticket_update", %{"id" => id, "story_context" => nil})

      assert updated.story_context == nil
    end

    test "a refusal is a tool error", %{ws: ws, coordinator: c} do
      task = issue!(ws)

      assert {:tool_error, message, _} =
               call(c, "ticket_update", %{"id" => task.id, "story_context" => @context})

      assert message =~ "epic"
    end

    test "ticket_show lists the open updates of an epic", %{ws: ws, coordinator: c} do
      {epic, a, b} = landed_epic!(ws)

      assert {:ok, shown} = call(c, "ticket_show", %{"id" => epic.id})
      assert Enum.map(shown.story_context_updates, & &1.child_id) == [a.id, b.id]
      assert shown.story_context_due =~ "2 children landed"
      assert shown.attention.cause == "story_context_update_due"
    end

    test "a worker and a refine session cannot set it", %{ws: ws} do
      epic = issue!(ws, %{issue_type: :epic})
      worker = %Scope{tier: :worker, workspace_id: ws.id, issue_id: epic.id}
      refine = %Scope{tier: :refine, workspace_id: ws.id, issue_id: epic.id}

      # A worker has no `ticket_update` at all.
      assert {:rpc_error, _, _} =
               call(worker, "ticket_update", %{"id" => epic.id, "story_context" => @context})

      assert {:rpc_error, _, _} =
               call(refine, "ticket_update", %{"id" => epic.id, "story_context" => @context})

      assert {:rpc_error, _, message} =
               call(refine, "ticket_create", %{
                 "title" => "sub-epic",
                 "issue_type" => "epic",
                 "story_context" => @context
               })

      assert message =~ "story_context"

      assert {:rpc_error, _, _} =
               call(worker, "ticket_create", %{
                 "title" => "sub-epic",
                 "parent_id" => epic.id,
                 "issue_type" => "epic",
                 "story_context" => @context
               })

      assert Ash.get!(Issue, epic.id).story_context == nil
    end
  end

  describe "story_context_updated" do
    test "marks some children and returns handled and open", %{ws: ws, coordinator: c} do
      {epic, a, b} = landed_epic!(ws)

      assert {:ok, result} =
               call(c, "story_context_updated", %{
                 "epic_id" => epic.id,
                 "children" => [a.id],
                 "note" => "plan updated"
               })

      assert Enum.map(result.handled, & &1.child_id) == [a.id]
      assert Enum.map(result.open, & &1.child_id) == [b.id]

      assert {:ok, result} =
               call(c, "story_context_updated", %{"epic_id" => epic.id, "all" => true})

      assert Enum.map(result.handled, & &1.child_id) == [b.id]
      assert result.open == []
      assert Ash.get!(Issue, epic.id).story_context_due == nil
    end

    test "rejects a child without an open row, and neither or both selections",
         %{ws: ws, coordinator: c} do
      {epic, a, _b} = landed_epic!(ws)

      assert {:tool_error, message, _} =
               call(c, "story_context_updated", %{
                 "epic_id" => epic.id,
                 "children" => ["bd-nope"]
               })

      assert message =~ "bd-nope"
      assert message =~ a.id

      for args <- [%{}, %{"all" => true, "children" => [a.id]}, %{"children" => []}] do
        assert {:tool_error, _, _} =
                 call(c, "story_context_updated", Map.put(args, "epic_id", epic.id))
      end

      assert {:tool_error, _, _} =
               call(c, "story_context_updated", %{"epic_id" => issue!(ws).id, "all" => true})
    end

    test "cannot reach another workspace's epic", %{ws: ws} do
      {epic, _, _} = landed_epic!(ws)

      {:ok, other} = Ash.create(Workspace, %{name: "sct-other", prefix: "sco"})
      scope = %Scope{tier: :coordinator, workspace_id: other.id, can_dispatch: true}

      assert {:tool_error, _, _} =
               call(scope, "story_context_updated", %{"epic_id" => epic.id, "all" => true})
    end

    test "is denied to workers and refine sessions", %{ws: ws} do
      {epic, _, _} = landed_epic!(ws)

      for tier <- [:worker, :refine] do
        scope = %Scope{tier: tier, workspace_id: ws.id, issue_id: epic.id}

        assert {:rpc_error, _, _} =
                 call(scope, "story_context_updated", %{"epic_id" => epic.id, "all" => true})
      end

      assert {:deny, _} = RefinePolicy.decision("story_context_updated")
      assert Ash.get!(Issue, epic.id).story_context_due
    end
  end
end
