defmodule ArchetoWeb.Api.IssueAcceptanceChecksTest do
  @moduledoc """
  bd-mag0uy: the acceptance check fields on `/api/issues`, and the check results
  on `/api/review_gate_rounds`.
  """
  use ArchetoWeb.ConnCase, async: false

  alias Archeto.ReviewGate.Round
  alias Archeto.Tasks.Workspace

  setup %{conn: conn} do
    n = System.unique_integer([:positive])

    ws =
      Ash.create!(Workspace, %{
        name: "acr-#{n}",
        prefix: "acr#{n}",
        config: %{"repo_paths" => %{"app" => "/srv/app"}, "review" => %{"required" => true}}
      })

    %{conn: put_req_header(conn, "accept", "application/json"), ws: ws}
  end

  defp items, do: [%{"id" => "c1", "text" => "tests pass", "verify" => %{"command" => "true"}}]

  test "create, update and show carry them", %{conn: conn, ws: ws} do
    created =
      conn
      |> post(~p"/api/issues", %{
        title: "t",
        workspace_id: ws.id,
        repo: "app",
        acceptance_checks: items(),
        acceptance_checks_path: "checks.json",
        acceptance_append_only: true
      })
      |> json_response(201)

    assert [%{"id" => "c1"}] = created["acceptance_checks"]
    assert created["acceptance_checks_path"] == "checks.json"
    assert created["acceptance_append_only"] == true

    updated =
      conn
      |> patch(~p"/api/issues/#{created["id"]}", %{
        acceptance_checks: [],
        acceptance_checks_path: ""
      })
      |> json_response(200)

    assert updated["acceptance_checks"] == []
    assert updated["acceptance_checks_path"] == nil

    shown = conn |> get(~p"/api/issues/#{created["id"]}") |> json_response(200)
    assert shown["acceptance_append_only"] == true
  end

  test "an item with a command and human is refused", %{conn: conn, ws: ws} do
    bad = [%{"id" => "c1", "text" => "t", "human" => true, "verify" => %{"command" => "true"}}]

    conn
    |> post(~p"/api/issues", %{title: "t", workspace_id: ws.id, acceptance_checks: bad})
    |> json_response(422)
  end

  test "the rounds listing carries the check results", %{conn: conn, ws: ws} do
    task = Ash.create!(Archeto.Tasks.Issue, %{title: "t", workspace_id: ws.id})
    results = %{"head_sha" => "abc", "items" => [%{"id" => "c1", "status" => "pass"}]}
    Ash.create!(Round, %{task_id: task.id, round: 1, role: :review, check_results: results})

    assert %{"data" => [%{"check_results" => ^results}]} =
             conn
             |> get(~p"/api/review_gate_rounds?task_id=#{task.id}")
             |> json_response(200)
  end
end
