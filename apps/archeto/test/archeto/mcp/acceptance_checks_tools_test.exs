defmodule Archeto.MCP.AcceptanceChecksToolsTest do
  @moduledoc """
  bd-mag0uy: `acceptance_checks`, `acceptance_checks_path` and
  `acceptance_append_only` over the MCP `ticket_*` tools, and the check results
  on `review_gate_rounds_list`.
  """
  use Archeto.DataCase, async: false

  alias Archeto.MCP.Scope
  alias Archeto.MCP.Tools.Task, as: TaskTools
  alias Archeto.ReviewGate.{Round, RoundsReport}
  alias Archeto.Tasks.{Dependency, Issue, Workspace}

  setup do
    ws = workspace!(%{"review" => %{"required" => true}})
    coordinator = %Scope{tier: :coordinator, workspace_id: ws.id, can_dispatch: true}
    %{ws: ws, coordinator: coordinator}
  end

  defp workspace!(config) do
    n = System.unique_integer([:positive])

    Ash.create!(Workspace, %{
      name: "ac-#{n}",
      prefix: "ac#{n}",
      config: Map.merge(%{"repo_paths" => %{"app" => "/srv/app"}}, config)
    })
  end

  defp issue!(ws, attrs \\ %{}),
    do: Ash.create!(Issue, Map.merge(%{title: "t", workspace_id: ws.id, repo: "app"}, attrs))

  defp items, do: [%{"id" => "c1", "text" => "tests pass", "verify" => %{"command" => "true"}}]

  test "ticket_create and ticket_update write them, ticket_show returns them", ctx do
    assert {:ok, created} =
             TaskTools.task_create(ctx.coordinator, %{
               "title" => "with checks",
               "repo" => "app",
               "acceptance_checks" => items(),
               "acceptance_checks_path" => "checks.json",
               "acceptance_append_only" => true
             })

    assert [%{"id" => "c1", "verify" => %{"command" => "true", "cwd" => "."}}] =
             created.acceptance_checks

    assert created.acceptance_checks_path == "checks.json"
    assert created.acceptance_append_only

    for full <- [false, true] do
      assert {:ok, shown} =
               TaskTools.task_show(ctx.coordinator, %{"id" => created.id, "full" => full})

      assert [%{"id" => "c1"}] = shown.acceptance_checks
      assert shown.acceptance_checks_path == "checks.json"
      assert shown.acceptance_append_only
    end

    assert {:ok, cleared} =
             TaskTools.task_update(ctx.coordinator, %{
               "id" => created.id,
               "acceptance_checks" => [],
               "acceptance_checks_path" => "",
               "acceptance_append_only" => false
             })

    assert cleared.acceptance_checks in [nil, []]
    assert cleared.acceptance_checks_path == nil
    refute cleared.acceptance_append_only
  end

  test "a ticket without checks reads as before on the slim view", ctx do
    task = issue!(ctx.ws)

    assert {:ok, shown} = TaskTools.task_show(ctx.coordinator, %{"id" => task.id})

    for key <- [:acceptance_checks, :acceptance_checks_path, :acceptance_append_only],
        do: refute(Map.has_key?(shown, key))
  end

  test "checks are refused where no gate would run them", ctx do
    ws = workspace!(%{})
    task = issue!(ws)
    scope = %{ctx.coordinator | workspace_id: ws.id}

    assert {:error, {_, message}} =
             TaskTools.task_update(scope, %{"id" => task.id, "acceptance_checks" => items()})

    assert message =~ "review"
  end

  test "a worker cannot set them", ctx do
    task = issue!(ctx.ws)
    worker = %Scope{tier: :worker, workspace_id: ctx.ws.id, task_id: task.id, issue_id: task.id}

    assert {:error, {:invalid, _}} =
             TaskTools.task_update_progress(worker, %{
               "id" => task.id,
               "acceptance_checks" => items()
             })

    assert Ash.get!(Issue, task.id).acceptance_checks == nil
  end

  test "a refine session sets them on its subtree's children, not on its own ticket", ctx do
    epic = issue!(ctx.ws, %{issue_type: :epic})
    child = issue!(ctx.ws)
    Ash.create!(Dependency, %{type: :parent_of, from_issue_id: epic.id, to_issue_id: child.id})
    refine = %Scope{tier: :refine, workspace_id: ctx.ws.id, issue_id: epic.id, session_id: "s"}

    assert {:ok, updated} =
             TaskTools.task_update(refine, %{"id" => child.id, "acceptance_checks" => items()})

    assert [%{"id" => "c1"}] = updated.acceptance_checks

    for {field, value} <- [
          {"acceptance_checks", items()},
          {"acceptance_checks_path", "c.json"},
          {"acceptance_append_only", true}
        ] do
      assert {:error, {:unauthorized, message}} =
               TaskTools.task_update(refine, %{"id" => epic.id, field => value})

      assert message =~ field
    end
  end

  test "the rounds listing carries the check results", ctx do
    task = issue!(ctx.ws)
    results = %{"head_sha" => "abc", "merge_base" => "def", "items" => [%{"id" => "c1"}]}

    Ash.create!(Round, %{task_id: task.id, round: 1, role: :review, check_results: results})

    assert %{rounds: [%{check_results: ^results}]} = RoundsReport.build(task.id, nil)
  end
end
