defmodule ArchetoWeb.Api.IssueStoryContextTest do
  @moduledoc """
  bd-2jtoqw: `story_context` over REST, and
  `POST /api/issues/:id/story_updated`, which `arb ticket story-updated` wraps.
  """
  use ArchetoWeb.ConnCase, async: false

  import Archeto.LifecycleFixtures

  alias Archeto.MCP.Scope
  alias Archeto.Tasks.{Dependency, Issue, Workspace}

  @story_context %{"repo" => "app", "ref" => "story/one", "path" => "planning/one"}

  setup %{conn: conn} do
    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "isc-#{System.unique_integer([:positive])}",
        prefix: "isc",
        config: %{
          "repo_paths" => %{"app" => "/nonexistent/isc-app"},
          "merge" => %{"strategy" => "direct"}
        }
      })

    {:ok, epic} =
      Ash.create(Issue, %{
        title: "story",
        issue_type: :epic,
        workspace_id: ws.id,
        story_context: @story_context
      })

    children =
      for n <- 1..2 do
        {:ok, child} = Ash.create(Issue, %{title: "child #{n}", workspace_id: ws.id})

        {:ok, _} =
          Ash.create(Dependency, %{
            from_issue_id: epic.id,
            to_issue_id: child.id,
            type: :parent_of
          })

        {:ok, _} = child |> put_state!(:active) |> Ash.update(%{}, action: :close)
        child
      end

    {:ok,
     conn: put_req_header(conn, "accept", "application/json"),
     ws: ws,
     epic: epic,
     children: children}
  end

  defp as(conn, token), do: put_req_header(conn, "authorization", "Bearer " <> token)
  defp coordinator(conn), do: as(conn, Scope.mint_coordinator(nil))

  defp story_updated(conn, epic, body),
    do: post(conn, "/api/issues/#{epic.id}/story_updated", body)

  test "the single-ticket read carries the story folder and the open landings", %{
    conn: conn,
    epic: epic,
    children: children
  } do
    body = conn |> coordinator() |> get("/api/issues/#{epic.id}") |> json_response(200)

    assert body["story_context"]["path"] == "planning/one"
    assert body["effective_story_context"]["ref"] == "story/one"
    assert body["story_context_due"] =~ "2 children landed"

    assert Enum.map(body["story_context_updates"], & &1["child_id"]) ==
             Enum.map(children, & &1.id)
  end

  test "a child reads the folder it inherits", %{conn: conn, children: [child | _]} do
    body = conn |> coordinator() |> get("/api/issues/#{child.id}") |> json_response(200)

    assert body["effective_story_context"]["path"] == "planning/one"
    refute Map.has_key?(body, "story_context_updates")
  end

  test "story_context is set with POST and PATCH, on epics only", %{conn: conn, ws: ws} do
    conn = coordinator(conn)

    created =
      conn
      |> post("/api/issues", %{
        title: "another story",
        issue_type: "epic",
        workspace_id: ws.id,
        story_context: @story_context
      })
      |> json_response(201)

    assert created["story_context"]["path"] == "planning/one"

    patched =
      conn
      |> patch("/api/issues/#{created["id"]}", %{
        story_context: %{@story_context | "path" => "planning/two"}
      })
      |> json_response(200)

    assert patched["story_context"]["path"] == "planning/two"

    refused =
      conn
      |> post("/api/issues", %{
        title: "not an epic",
        workspace_id: ws.id,
        story_context: @story_context
      })
      |> json_response(422)

    assert inspect(refused["error"]) =~ "epic"
  end

  test "story_context can be cleared with PATCH", %{conn: conn, epic: epic} do
    body =
      conn
      |> coordinator()
      |> patch("/api/issues/#{epic.id}", %{story_context: nil})
      |> json_response(200)

    assert body["story_context"] == nil
  end

  test "marks the named children handled and returns what is still open", %{
    conn: conn,
    epic: epic,
    children: [first, second]
  } do
    body =
      conn
      |> coordinator()
      |> story_updated(epic, %{children: [first.id], note: "folded in"})
      |> json_response(200)

    assert body["epic_id"] == epic.id
    assert [%{"child_id" => handled}] = body["handled"]
    assert handled == first.id
    assert [%{"child_id" => open}] = body["open"]
    assert open == second.id
  end

  test "all: true handles every open landing", %{conn: conn, epic: epic} do
    body = conn |> coordinator() |> story_updated(epic, %{all: true}) |> json_response(200)

    assert length(body["handled"]) == 2
    assert body["open"] == []
  end

  test "a child without an open landing is rejected and nothing is handled", %{
    conn: conn,
    epic: epic,
    children: [first, second]
  } do
    body =
      conn
      |> coordinator()
      |> story_updated(epic, %{children: [first.id, "isc-nope"]})
      |> json_response(422)

    assert body["error"]["message"] =~ "isc-nope"
    assert body["error"]["message"] =~ second.id

    after_read = conn |> coordinator() |> get("/api/issues/#{epic.id}") |> json_response(200)
    assert length(after_read["story_context_updates"]) == 2
  end

  test "needs children or all, not both", %{conn: conn, epic: epic, children: [first | _]} do
    for params <- [%{}, %{all: true, children: [first.id]}, %{children: "nope"}] do
      body = conn |> coordinator() |> story_updated(epic, params) |> json_response(400)
      assert body["error"]["message"] =~ "children"
    end
  end

  test "an unknown ticket is a 404", %{conn: conn} do
    conn
    |> coordinator()
    |> post("/api/issues/isc-nope/story_updated", %{all: true})
    |> json_response(404)
  end

  test "a worker and a refine token are refused", %{conn: conn, ws: ws, epic: epic} do
    session = Ash.create!(Archeto.Sessions.Session, %{cwd: "/tmp/isc-refine"})

    for token <- [
          Scope.mint_worker(epic, "app"),
          Scope.mint_refine(session.id, ws.id, epic.id)
        ] do
      conn |> as(token) |> story_updated(epic, %{all: true}) |> json_response(403)
    end

    body = conn |> coordinator() |> get("/api/issues/#{epic.id}") |> json_response(200)
    assert length(body["story_context_updates"]) == 2
  end
end
