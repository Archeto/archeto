defmodule ArchetoWeb.Api.IssueReferenceReposTest do
  @moduledoc "bd-6hu632: `reference_repos` on `/api/issues`."
  use ArchetoWeb.ConnCase, async: false

  alias Archeto.Tasks.{Dependency, Issue, Workspace}

  setup %{conn: conn} do
    n = System.unique_integer([:positive])

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "api-rr-#{n}",
        prefix: "ar#{n}",
        config: %{"repo_paths" => %{"app" => "/srv/app", "specs" => "/srv/specs"}}
      })

    {:ok, conn: put_req_header(conn, "accept", "application/json"), ws: ws}
  end

  defp refs(ref), do: [%{"repo" => "specs", "ref" => ref}]

  test "create, update and show", %{conn: conn, ws: ws} do
    created =
      conn
      |> post(~p"/api/issues", %{
        title: "a",
        workspace_id: ws.id,
        repo: "app",
        reference_repos: refs("main")
      })
      |> json_response(201)

    id = created["id"]
    assert created["reference_repos"] == refs("main")

    updated =
      conn
      |> patch(~p"/api/issues/#{id}", %{reference_repos: refs("v1")})
      |> json_response(200)

    assert updated["reference_repos"] == refs("v1")

    shown = conn |> get(~p"/api/issues/#{id}") |> json_response(200)

    assert shown["effective_reference_repos"] == [
             %{"repo" => "specs", "ref" => "v1", "source" => "ticket", "epic_id" => nil}
           ]
  end

  test "show lists what an epic passes down", %{conn: conn, ws: ws} do
    epic =
      Ash.create!(Issue, %{
        title: "e",
        workspace_id: ws.id,
        repo: "app",
        issue_type: :epic,
        reference_repos: refs("main")
      })

    child = Ash.create!(Issue, %{title: "c", workspace_id: ws.id, repo: "app"})
    Ash.create!(Dependency, %{type: :parent_of, from_issue_id: epic.id, to_issue_id: child.id})

    shown = conn |> get(~p"/api/issues/#{child.id}") |> json_response(200)
    assert [%{"source" => "epic", "epic_id" => epic_id}] = shown["effective_reference_repos"]
    assert epic_id == epic.id
  end

  test "an unconfigured repo is a 422", %{conn: conn, ws: ws} do
    conn =
      post(conn, ~p"/api/issues", %{
        title: "a",
        workspace_id: ws.id,
        repo: "app",
        reference_repos: [%{"repo" => "nope", "ref" => "main"}]
      })

    assert conn.status == 422
  end
end
