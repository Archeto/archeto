defmodule ArchetoWeb.TaskDetailStoryContextTest do
  @moduledoc """
  bd-2jtoqw: the epic page's STORY FOLDER panel — the landed children the
  folder does not reflect yet, and the operator's "Mark handled".
  """
  use ArchetoWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Archeto.LifecycleFixtures
  import ArchetoWeb.TaskDetailLiveHelpers

  alias Archeto.Tasks.{Dependency, Issue, StoryContextUpdates, Workspace}

  setup do
    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "tsc-#{System.unique_integer([:positive])}",
        prefix: "tsc",
        config: %{
          "repo_paths" => %{"app" => "/nonexistent/tsc-app"},
          "merge" => %{"strategy" => "direct"}
        }
      })

    {:ok, epic} =
      Ash.create(Issue, %{
        title: "story",
        issue_type: :epic,
        workspace_id: ws.id,
        story_context: %{"repo" => "app", "ref" => "story/one", "path" => "planning/one"}
      })

    {:ok, ws: ws, epic: epic}
  end

  defp landed_child(ws, epic, title) do
    {:ok, child} = Ash.create(Issue, %{title: title, workspace_id: ws.id})

    {:ok, _} =
      Ash.create(Dependency, %{from_issue_id: epic.id, to_issue_id: child.id, type: :parent_of})

    {:ok, _} = child |> put_state!(:active) |> Ash.update(%{}, action: :close)
    child
  end

  defp open_ids(epic),
    do: epic.id |> then(&Ash.get!(Issue, &1)) |> StoryContextUpdates.open_rows() |> ids()

  defp ids(rows), do: Enum.map(rows, & &1.child_id)

  test "lists the landed children and marks all of them handled", %{
    conn: conn,
    ws: ws,
    epic: epic
  } do
    a = landed_child(ws, epic, "alpha")
    b = landed_child(ws, epic, "beta")

    {:ok, view, _html} = live_task(conn, ~p"/tasks/#{epic.id}")

    assert has_element?(view, "#panel-story-context", "planning/one")
    assert has_element?(view, "#story-context-due", "2 children landed")
    assert has_element?(view, "#story-row-#{a.id}", "alpha")
    assert has_element?(view, "#story-row-#{b.id}", "beta")

    view |> form("#story-updated-form") |> render_submit()

    assert open_ids(epic) == []
    refute has_element?(view, "#story-updated-form")
    assert has_element?(view, "#story-context-clean")
    refute has_element?(view, "#task-attention")
  end

  test "an unticked child stays open, and the note is kept", %{conn: conn, ws: ws, epic: epic} do
    a = landed_child(ws, epic, "alpha")
    b = landed_child(ws, epic, "beta")

    {:ok, view, _html} = live_task(conn, ~p"/tasks/#{epic.id}")

    view
    |> form("#story-updated-form")
    |> render_change(%{"story" => %{"children" => [a.id], "note" => "folded in"}})

    refute has_element?(view, "#story-check-#{b.id}[checked]")
    view |> form("#story-updated-form") |> render_submit()

    assert open_ids(epic) == [b.id]
    assert has_element?(view, "#story-row-#{b.id}")
    refute has_element?(view, "#story-row-#{a.id}")

    [row] =
      Archeto.Tasks.StoryContextUpdate
      |> Ash.read!()
      |> Enum.filter(&(&1.child_id == a.id))

    assert row.note == "folded in"
    assert row.handled_by == "operator"
  end

  test "nothing ticked handles nothing and says so", %{conn: conn, ws: ws, epic: epic} do
    a = landed_child(ws, epic, "alpha")
    {:ok, view, _html} = live_task(conn, ~p"/tasks/#{epic.id}")

    html =
      view
      |> form("#story-updated-form")
      |> render_submit(%{"story" => %{"children" => [""]}})

    assert html =~ "name the children"
    assert open_ids(epic) == [a.id]
  end

  test "a child landing while the page is open appears", %{conn: conn, ws: ws, epic: epic} do
    {:ok, view, _html} = live_task(conn, ~p"/tasks/#{epic.id}")
    assert has_element?(view, "#story-context-clean")

    late = landed_child(ws, epic, "late")
    render_task(view)

    assert has_element?(view, "#story-row-#{late.id}")
  end

  test "a ticket without a story folder has no panel", %{conn: conn, ws: ws} do
    {:ok, plain} =
      Ash.create(Issue, %{title: "plain epic", issue_type: :epic, workspace_id: ws.id})

    {:ok, view, _html} = live_task(conn, ~p"/tasks/#{plain.id}")

    refute has_element?(view, "#panel-story-context")
  end
end
