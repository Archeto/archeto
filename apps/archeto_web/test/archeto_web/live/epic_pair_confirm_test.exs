defmodule ArchetoWeb.EpicPairConfirmTest do
  @moduledoc """
  bd-3u5jb2: the operator's side of an epic pair session on the ticket page —
  **Confirm promotion** for each Backlog ticket under the epic while the
  session lives (the only way such a session may promote one), and Done's
  outcome.
  """
  use ArchetoWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Archeto.LifecycleFixtures
  import ArchetoWeb.TaskDetailLiveHelpers

  alias Archeto.Sessions.PromotionGrants
  alias Archeto.Sessions.Session
  alias Archeto.Tasks.Dependencies
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.Workspace

  setup do
    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "epic-confirm-#{System.unique_integer([:positive])}",
        prefix: "ecf#{System.unique_integer([:positive])}",
        config: %{"repo_paths" => %{"specs" => "/srv/nowhere/specs"}}
      })

    epic =
      Ash.create!(Issue, %{
        title: "Auth",
        workspace_id: ws.id,
        issue_type: :epic,
        story_context: %{"repo" => "specs", "ref" => "story/auth", "path" => "plans/auth"}
      })

    child = child!(epic, epic, "in backlog")
    grandchild = child!(epic, child, "deeper")
    queued = epic |> child!(epic, "already ready") |> put_state!(:queued)

    {:ok, ws: ws, epic: epic, child: child, grandchild: grandchild, queued: queued}
  end

  defp child!(epic, parent, title) do
    issue =
      Ash.create!(Issue, %{title: title, workspace_id: epic.workspace_id, acceptance: "- ac"})

    {:ok, _} = Dependencies.add(parent.id, issue.id, :parent_of)
    issue
  end

  defp session!(epic) do
    Ash.create!(Session, %{
      cwd: "/tmp/epic-confirm",
      kind: :pair,
      issue_id: epic.id,
      workspace_id: epic.workspace_id,
      pair_context: %{"kind" => "epic", "mount_scope" => "epic-pair-" <> epic.id}
    })
  end

  test "offers a confirmation for each Backlog ticket under the epic", ctx do
    session = session!(ctx.epic)
    {:ok, view, _html} = live_task(ctx.conn, ~p"/tasks/#{ctx.epic.id}")

    assert has_element?(view, "#panel-epic-pair-promotions")
    assert has_element?(view, "#confirm-promotion-#{ctx.child.id}")
    assert has_element?(view, "#confirm-promotion-#{ctx.grandchild.id}")
    refute has_element?(view, "#confirm-promotion-#{ctx.queued.id}")
    refute PromotionGrants.granted?(session.id, ctx.child.id)
  end

  test "a click grants that one promotion", ctx do
    session = session!(ctx.epic)
    {:ok, view, _html} = live_task(ctx.conn, ~p"/tasks/#{ctx.epic.id}")

    view |> element("#confirm-promotion-#{ctx.child.id}") |> render_click()

    assert PromotionGrants.granted?(session.id, ctx.child.id)
    refute PromotionGrants.granted?(session.id, ctx.grandchild.id)
    assert has_element?(view, "#confirm-promotion-#{ctx.child.id}[disabled]", "Confirmed")
  end

  test "a ticket that left Backlog meanwhile is refused with a reason", ctx do
    session = session!(ctx.epic)
    {:ok, view, _html} = live_task(ctx.conn, ~p"/tasks/#{ctx.epic.id}")
    put_state!(ctx.child, :queued)

    render_click(view, "confirm_promotion", %{"id" => ctx.child.id})

    refute PromotionGrants.granted?(session.id, ctx.child.id)
    assert has_element?(view, "#toast-error", "Backlog")
  end

  test "nothing to confirm without a live session", ctx do
    {:ok, view, _html} = live_task(ctx.conn, ~p"/tasks/#{ctx.epic.id}")

    refute has_element?(view, "#panel-epic-pair-promotions")
  end

  test "an epic offers Pair only with a story context", ctx do
    {:ok, view, _html} = live_task(ctx.conn, ~p"/tasks/#{ctx.epic.id}")
    assert has_element?(view, "#task-pair")

    plain =
      Ash.create!(Issue, %{title: "no story", workspace_id: ctx.ws.id, issue_type: :epic})

    {:ok, view, _html} = live_task(ctx.conn, ~p"/tasks/#{plain.id}")
    refute has_element?(view, "#task-pair")
  end

  test "Done's outcomes are reported as what happened" do

    for {result, message} <- [
          {%{route: :pushed, sha: "abc123abc123abc123"}, "pushed to the story branch"},
          {%{route: :no_changes}, "nothing was pushed"}
        ] do
      socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}}}
      flashed = ArchetoWeb.PairEntry.done_result(socket, {:ok, result})

      assert flashed.assigns.flash["info"] =~ message
    end
  end
end
