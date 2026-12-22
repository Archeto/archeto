defmodule Archeto.MCP.ReferenceReposToolsTest do
  @moduledoc """
  bd-6hu632: `reference_repos` over the MCP `ticket_*` tools, and
  `effective_reference_repos` on `ticket_show`.
  """
  use Archeto.DataCase, async: false

  alias Archeto.MCP.Scope
  alias Archeto.MCP.Tools.Task, as: TaskTools
  alias Archeto.Tasks.{Dependency, Issue, Workspace}

  setup do
    n = System.unique_integer([:positive])

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "rr-#{n}",
        prefix: "rr#{n}",
        config: %{"repo_paths" => %{"app" => "/srv/app", "specs" => "/srv/specs"}}
      })

    coordinator = %Scope{tier: :coordinator, workspace_id: ws.id, can_dispatch: true}
    %{ws: ws, coordinator: coordinator}
  end

  defp issue!(ws, attrs \\ %{}),
    do: Ash.create!(Issue, Map.merge(%{title: "t", workspace_id: ws.id, repo: "app"}, attrs))

  defp child_of!(ws, parent) do
    child = issue!(ws)
    Ash.create!(Dependency, %{type: :parent_of, from_issue_id: parent.id, to_issue_id: child.id})
    child
  end

  defp refs(ref), do: [%{"repo" => "specs", "ref" => ref}]

  test "ticket_create and ticket_update write them", ctx do
    assert {:ok, created} =
             TaskTools.task_create(ctx.coordinator, %{
               "title" => "with refs",
               "repo" => "app",
               "reference_repos" => refs("main")
             })

    assert created.reference_repos == refs("main")

    assert {:ok, updated} =
             TaskTools.task_update(ctx.coordinator, %{
               "id" => created.id,
               "reference_repos" => refs("v1")
             })

    assert updated.reference_repos == refs("v1")

    assert {:ok, %{reference_repos: []}} =
             TaskTools.task_update(ctx.coordinator, %{
               "id" => created.id,
               "reference_repos" => []
             })
  end

  test "a bad entry is refused", ctx do
    task = issue!(ctx.ws)

    for bad <- [["specs@main"], "specs", [%{"repo" => "nope", "ref" => "main"}]] do
      assert {:error, {:invalid, message}} =
               TaskTools.task_update(ctx.coordinator, %{
                 "id" => task.id,
                 "reference_repos" => bad
               })

      assert message =~ "reference_repos"
    end
  end

  test "ticket_show returns the effective entries, inherited ones included", ctx do
    epic = issue!(ctx.ws, %{issue_type: :epic, reference_repos: refs("main")})
    child = child_of!(ctx.ws, epic)

    for full <- [false, true] do
      assert {:ok, shown} =
               TaskTools.task_show(ctx.coordinator, %{"id" => child.id, "full" => full})

      assert shown.effective_reference_repos == [
               %{repo: "specs", ref: "main", source: "epic", epic_id: epic.id}
             ]

      assert shown.reference_repos == []
      refute Map.has_key?(shown, :reference_repos_error)
    end
  end

  test "ticket_show names the disagreement between two equally near epics", ctx do
    child = issue!(ctx.ws)

    for ref <- ["main", "v1"] do
      epic = issue!(ctx.ws, %{issue_type: :epic, reference_repos: refs(ref)})
      Ash.create!(Dependency, %{type: :parent_of, from_issue_id: epic.id, to_issue_id: child.id})
    end

    assert {:ok, shown} = TaskTools.task_show(ctx.coordinator, %{"id" => child.id})
    assert shown.effective_reference_repos == []
    assert shown.reference_repos_error =~ "ambiguous"
  end

  test "a worker cannot set them", ctx do
    task = issue!(ctx.ws)

    worker = %Scope{tier: :worker, workspace_id: ctx.ws.id, task_id: task.id, issue_id: task.id}

    assert {:error, {:unauthorized, _}} =
             TaskTools.task_create(worker, %{
               "title" => "follow-up",
               "parent_id" => task.id,
               "reference_repos" => refs("main")
             })

    assert {:error, {:invalid, _}} =
             TaskTools.task_update_progress(worker, %{
               "id" => task.id,
               "reference_repos" => refs("main")
             })

    assert Ash.get!(Issue, task.id).reference_repos == []
  end

  test "a refine session sets them on its subtree's children, not on its own ticket", ctx do
    epic = issue!(ctx.ws, %{issue_type: :epic})
    child = child_of!(ctx.ws, epic)
    refine = %Scope{tier: :refine, workspace_id: ctx.ws.id, issue_id: epic.id, session_id: "s"}

    assert {:ok, updated} =
             TaskTools.task_update(refine, %{"id" => child.id, "reference_repos" => refs("main")})

    assert updated.reference_repos == refs("main")

    assert {:error, {:unauthorized, message}} =
             TaskTools.task_update(refine, %{"id" => epic.id, "reference_repos" => refs("main")})

    assert message =~ "reference_repos"
  end

  # History and corpus rows are loaded with a column list; a column left out of
  # it reaches the serializer as `Ash.NotLoaded`, which no JSON encoder takes.
  test "run list rows carry reference_refs and encode", ctx do
    task = issue!(ctx.ws)
    pinned = [%{"repo" => "specs", "ref" => "main", "sha" => String.duplicate("a", 40)}]

    Ash.create!(Archeto.Workers.Run, %{
      task_id: task.id,
      workspace_id: ctx.ws.id,
      repo: "app",
      reference_refs: pinned,
      started_at: DateTime.utc_now()
    })

    for runs <- [
          Archeto.Workers.Runs.history(%{task_id: task.id}, workspace_id: ctx.ws.id, limit: 5),
          Archeto.Workers.Runs.corpus(task.id, 5)
        ] do
      assert [row] = Enum.map(runs, &Archeto.Workers.Serializer.run_summary/1)
      assert row.reference_refs == pinned
      assert {:ok, _} = Jason.encode(row)
    end
  end
end
