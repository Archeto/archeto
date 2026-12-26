defmodule ArchetoWeb.Api.ScreenshotCapturesTest do
  @moduledoc "bd-utkc2j: `GET /api/screenshots/{captures,summary}` and their MCP parity."
  use ArchetoWeb.ConnCase, async: false

  alias Archeto.MCP.{Catalog, Scope}
  alias Archeto.Repo
  alias Archeto.Screenshots.CaptureRecord
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.Workspace

  @coordinator %Scope{tier: :coordinator, workspace_id: nil}

  setup %{conn: conn} do
    n = System.unique_integer([:positive])

    {:ok, ws} = Ash.create(Workspace, %{name: "shot-#{n}", prefix: "sh", config: repo_config()})

    {:ok, other} =
      Ash.create(Workspace, %{name: "shot-other-#{n}", prefix: "so", config: repo_config()})

    task = ticket!(ws)
    foreign = ticket!(other)

    capture!(task, "captured", pair_count: 1)
    capture!(task, "failed", failure_code: "boot_failed", reason: "x")
    capture!(task, "skipped", reason: "deps_changed: mix.lock")
    capture!(foreign, "captured", [])

    Repo.insert!(%Archeto.Attachments.Attachment{
      task_id: task.id,
      workspace_id: ws.id,
      filename: "a.png",
      content_type: "image/png",
      byte_size: 1,
      sha256: "s",
      source: "arbiter-capture",
      head_sha: "head"
    })

    {:ok,
     conn: put_req_header(conn, "accept", "application/json"),
     ws: ws,
     other: other,
     task: task}
  end

  defp repo_config, do: %{"repo_paths" => %{"org/a" => "/nonexistent/a"}}

  defp ticket!(ws) do
    {:ok, issue} =
      Ash.create(Issue, %{title: "t", workspace_id: ws.id, repo: "org/a", issue_type: :task})

    issue
  end

  defp capture!(issue, state, attrs) do
    Repo.insert!(
      struct(
        CaptureRecord,
        [
          task_id: issue.id,
          workspace_id: issue.workspace_id,
          head_sha: "head",
          base_sha: "base",
          config_hash: "cfg",
          state: state
        ] ++ attrs
      )
    )
  end

  # `since` is relative to each call's clock.
  defp comparable(body), do: Map.delete(body, "since")

  defp mcp(tool, args) do
    assert {:ok, result} = Catalog.call(@coordinator, tool, args)
    result |> Jason.encode!() |> Jason.decode!() |> comparable()
  end

  test "captures renders the MCP list body", %{conn: conn, ws: ws} do
    rest =
      conn
      |> get(~p"/api/screenshots/captures", %{workspace: ws.name, days: "3"})
      |> json_response(200)

    assert rest["count"] == 3
    assert rest["days"] == 3
    assert rest["workspace_id"] == ws.id

    assert comparable(rest) ==
             mcp("screenshot_captures_list", %{"workspace" => ws.name, "days" => 3})
  end

  test "summary renders the MCP summary body", %{conn: conn, ws: ws} do
    rest = conn |> get(~p"/api/screenshots/summary", %{workspace: ws.id}) |> json_response(200)

    assert [
             %{
               "repo" => "org/a",
               "captured" => 1,
               "delivered" => 1,
               "failed" => 1,
               "failures" => [%{"code" => "boot_failed", "stage" => nil, "count" => 1}],
               "skipped_by_kind" => %{"deps_changed" => 1}
             }
           ] = rest["repos"]

    assert comparable(rest) == mcp("screenshot_captures_summary", %{"workspace" => ws.id})
  end

  test "rejects a bad days or state", %{conn: conn} do
    assert conn |> get(~p"/api/screenshots/summary", %{days: "0"}) |> json_response(400)
    assert conn |> get(~p"/api/screenshots/captures", %{state: "nope"}) |> json_response(400)
  end

  test "a research_read worker reads only its own workspace", ctx do
    token = Scope.mint_worker(ctx.task, nil, permissions: ["research_read"])
    auth = fn -> build_conn() |> put_req_header("authorization", "Bearer #{token}") end

    body = auth.() |> get(~p"/api/screenshots/captures") |> json_response(200)
    assert body["workspace_id"] == ctx.ws.id
    assert body["count"] == 3

    assert auth.()
           |> get(~p"/api/screenshots/summary", %{workspace: ctx.other.id})
           |> json_response(403)

    plain = Scope.mint_worker(ctx.task)

    assert build_conn()
           |> put_req_header("authorization", "Bearer #{plain}")
           |> get(~p"/api/screenshots/summary")
           |> json_response(403)
  end
end
