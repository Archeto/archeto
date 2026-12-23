defmodule Archeto.MCP.EpicPairScopeTest do
  @moduledoc """
  bd-3u5jb2, design §6.2: the `:epic_pair` token tier. It may create, edit and
  order children inside its epic's subtree and nothing else, never dispatches,
  stops with its session, and promotes a child only when the operator confirmed
  that one promotion.
  """
  use Archeto.DataCase, async: false

  import Archeto.LifecycleFixtures, only: [put_state!: 2]

  alias Archeto.MCP.Catalog
  alias Archeto.MCP.EpicPairPolicy
  alias Archeto.MCP.RefinePolicy
  alias Archeto.MCP.Scope
  alias Archeto.Sessions
  alias Archeto.Sessions.PromotionGrants
  alias Archeto.Tasks.Dependencies
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.Workspace
  alias Archeto.Test.SessionEnv
  alias Archeto.Test.SessionRunnerStub

  setup do
    SessionEnv.sandbox("epic-pair-scope")
    SessionRunnerStub.reset()

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "eps-#{System.unique_integer([:positive])}",
        prefix: "eps",
        config: %{}
      })

    make = fn title, attrs ->
      {:ok, issue} =
        Ash.create(
          Issue,
          Map.merge(%{title: title, workspace_id: ws.id, acceptance: "- ac"}, attrs)
        )

      issue
    end

    epic = make.("the epic", %{issue_type: :epic})
    child = make.("a child", %{})
    second = make.("another child", %{})
    outside = make.("an unrelated ticket", %{})
    {:ok, _} = Dependencies.add(epic.id, child.id, :parent_of)
    {:ok, _} = Dependencies.add(epic.id, second.id, :parent_of)

    {:ok, session} = Sessions.launch(runner: SessionRunnerStub)
    token = Scope.mint_epic_pair(session.id, ws.id, epic.id)
    {:ok, scope} = Scope.from_token(token)

    {:ok,
     ws: ws,
     epic: epic,
     child: child,
     second: second,
     outside: outside,
     session: session,
     token: token,
     scope: scope}
  end

  defp call(scope, tool, args), do: Catalog.call(scope, tool, args)

  defp reload(issue), do: Ash.get!(Issue, issue.id)

  describe "the token" do
    test "is bound to the workspace, the epic and the session", ctx do
      assert :epic_pair in Scope.tiers()
      assert ctx.scope.tier == :epic_pair
      assert ctx.scope.workspace_id == ctx.ws.id
      assert ctx.scope.issue_id == ctx.epic.id
      assert ctx.scope.session_id == ctx.session.id
      assert ctx.scope.task_id == nil
      refute ctx.scope.can_dispatch
    end

    test "never carries dispatch, whatever the claim says", ctx do
      forged =
        Archeto.MCP.mint(%{
          tier: :epic_pair,
          workspace_id: ctx.ws.id,
          issue_id: ctx.epic.id,
          session_id: ctx.session.id,
          can_dispatch: true,
          depth: 0
        })

      assert {:ok, %Scope{tier: :epic_pair, can_dispatch: false}} = Scope.from_token(forged)
    end

    test "a claim without a session, workspace or epic does not decode", ctx do
      base = %{
        tier: :epic_pair,
        workspace_id: ctx.ws.id,
        issue_id: ctx.epic.id,
        session_id: ctx.session.id,
        depth: 0
      }

      for key <- [:workspace_id, :issue_id, :session_id] do
        assert {:error, :invalid} =
                 base |> Map.delete(key) |> Archeto.MCP.mint() |> Scope.from_token()
      end
    end

    test "stops working when the session ends", ctx do
      {:ok, _} = Sessions.kill(ctx.session.id, runner: SessionRunnerStub)
      assert {:error, :revoked} = Scope.from_token(ctx.token)
    end

    test "reads default to the epic and are workspace-wide", ctx do
      assert Scope.own_task(ctx.scope, nil) == {:ok, ctx.epic.id}
      assert Scope.own_task(ctx.scope, ctx.outside.id) == {:ok, ctx.outside.id}
      assert {:ok, %{id: _}} = call(ctx.scope, "ticket_show", %{"id" => ctx.outside.id})
    end
  end

  describe "the tool table" do
    test "decides every catalog tool" do
      undecided =
        for tool <- Catalog.all(), EpicPairPolicy.decision(tool.name) == :undecided, do: tool.name

      assert undecided == []
    end

    test "names no tool that does not exist" do
      catalog = MapSet.new(Catalog.all(), & &1.name)
      assert Enum.reject(EpicPairPolicy.decided(), &MapSet.member?(catalog, &1)) == []
    end

    test "allows the refine reads and subtree writes, and pair_done" do
      assert Enum.sort(EpicPairPolicy.allowed()) ==
               Enum.sort(RefinePolicy.allowed() ++ ["pair_done"])
    end

    test "is what the session sees", ctx do
      visible =
        ctx.scope
        |> Catalog.visible()
        |> Enum.map(& &1.name)
        |> Enum.reject(&Map.has_key?(Catalog.legacy_aliases(), &1))

      assert Enum.sort(visible) == Enum.sort(EpicPairPolicy.allowed())
    end

    test "refuses everything that dispatches, closes, ranks, binds or administers", ctx do
      for tool <- ~w(worker_dispatch worker_resume worker_review ticket_close ticket_reopen
                     ticket_verify ticket_demote ticket_rank ticket_create_batch
                     story_context_updated pair_open pair_end workspace_config_set
                     inbox_check message_send coordinator_inbox breaker_reset) do
        assert {:rpc_error, _code, message} = call(ctx.scope, tool, %{}), tool
        assert message =~ "epic pair", tool
      end
    end
  end

  describe "writes stay inside the epic's subtree" do
    test "ticket_create files a child of the epic", ctx do
      assert {:ok, %{id: id, parent_id: parent}} =
               call(ctx.scope, "ticket_create", %{
                 "title" => "new slice",
                 "acceptance" => "- ac",
                 "no_lint" => true
               })

      assert parent == ctx.epic.id
      assert Archeto.Tasks.Dependencies.in_parent_subtree?(ctx.epic.id, id)
    end

    test "ticket_create under a ticket outside the subtree is refused", ctx do
      assert {:rpc_error, _, message} =
               call(ctx.scope, "ticket_create", %{
                 "title" => "elsewhere",
                 "parent_id" => ctx.outside.id
               })

      assert message =~ "epic pair"
    end

    test "ticket_update edits a child and the epic's text, not an outside ticket", ctx do
      assert {:ok, _} =
               call(ctx.scope, "ticket_update", %{"id" => ctx.child.id, "title" => "renamed"})

      assert reload(ctx.child).title == "renamed"

      assert {:ok, _} =
               call(ctx.scope, "ticket_update", %{"id" => ctx.epic.id, "description" => "plan"})

      assert {:rpc_error, _, _} =
               call(ctx.scope, "ticket_update", %{"id" => ctx.outside.id, "title" => "nope"})

      assert {:rpc_error, _, _} =
               call(ctx.scope, "ticket_update_progress", %{
                 "id" => ctx.outside.id,
                 "notes" => "nope"
               })
    end

    test "cannot change the story binding, references or type of the epic", ctx do
      for attrs <- [
            %{"story_context" => %{"repo" => "a", "ref" => "b", "path" => "c"}},
            %{"reference_repos" => []},
            %{"issue_type" => "task"},
            %{"state" => "queued"}
          ] do
        args = Map.put(attrs, "id", ctx.epic.id)
        assert {kind, _, _} = call(ctx.scope, "ticket_update", args)
        assert kind in [:rpc_error, :tool_error], inspect(attrs)
      end

      assert reload(ctx.epic).issue_type == :epic
    end

    test "cannot change a child's story binding either", ctx do
      assert {:rpc_error, _, _} =
               call(ctx.scope, "ticket_update", %{
                 "id" => ctx.child.id,
                 "story_context" => %{"repo" => "a", "ref" => "b", "path" => "c"}
               })
    end

    test "orders children with dependency edges", ctx do
      args = %{
        "from_issue_id" => ctx.second.id,
        "to_issue_id" => ctx.child.id,
        "type" => "depends_on"
      }

      assert {:ok, _} = call(ctx.scope, "dep_add", args)
      assert {:ok, %{removed: 1}} = call(ctx.scope, "dep_remove", args)
    end

    test "cannot adopt an outside ticket or wire two outside ones", ctx do
      assert {:rpc_error, _, _} =
               call(ctx.scope, "dep_add", %{
                 "from_issue_id" => ctx.epic.id,
                 "to_issue_id" => ctx.outside.id,
                 "type" => "parent_of"
               })

      {:ok, other} =
        Ash.create(Issue, %{title: "other", workspace_id: ctx.ws.id, acceptance: "- ac"})

      assert {:rpc_error, _, _} =
               call(ctx.scope, "dep_add", %{
                 "from_issue_id" => ctx.outside.id,
                 "to_issue_id" => other.id,
                 "type" => "depends_on"
               })
    end
  end

  describe "promotion needs the operator's confirmation, one per promotion" do
    test "is refused without it, and the ticket stays in Backlog", ctx do
      assert {:rpc_error, _, message} =
               call(ctx.scope, "ticket_promote", %{"id" => ctx.child.id})

      assert message =~ "operator"
      assert reload(ctx.child).state == :backlog
    end

    test "succeeds for the confirmed child, once", ctx do
      :ok = PromotionGrants.grant(ctx.session.id, ctx.child.id)

      assert {:ok, _} = call(ctx.scope, "ticket_promote", %{"id" => ctx.child.id})
      assert reload(ctx.child).state == :queued

      put_state!(reload(ctx.child), :backlog)
      assert {:rpc_error, _, _} = call(ctx.scope, "ticket_promote", %{"id" => ctx.child.id})
    end

    test "a confirmation is for that ticket and that session only", ctx do
      :ok = PromotionGrants.grant(ctx.session.id, ctx.child.id)
      :ok = PromotionGrants.grant(Ecto.UUID.generate(), ctx.second.id)

      assert {:rpc_error, _, _} = call(ctx.scope, "ticket_promote", %{"id" => ctx.second.id})
      assert reload(ctx.second).state == :backlog
    end

    test "a bulk promotion promotes only the confirmed ids", ctx do
      :ok = PromotionGrants.grant(ctx.session.id, ctx.child.id)

      assert {:ok, %{results: results}} =
               call(ctx.scope, "ticket_promote", %{"ids" => [ctx.child.id, ctx.second.id]})

      assert length(results) == 2
      assert reload(ctx.child).state == :queued
      assert reload(ctx.second).state == :backlog
    end

    test "an expired confirmation does not count", ctx do
      :ok = PromotionGrants.grant(ctx.session.id, ctx.child.id, ttl_ms: 0)

      assert {:rpc_error, _, _} = call(ctx.scope, "ticket_promote", %{"id" => ctx.child.id})
    end

    test "a refused promotion keeps the confirmation", ctx do
      {:ok, bare} = Ash.create(Issue, %{title: "no acceptance", workspace_id: ctx.ws.id})
      {:ok, _} = Dependencies.add(ctx.epic.id, bare.id, :parent_of)
      :ok = PromotionGrants.grant(ctx.session.id, bare.id)

      assert {:tool_error, _, _} = call(ctx.scope, "ticket_promote", %{"id" => bare.id})
      assert PromotionGrants.granted?(ctx.session.id, bare.id)
    end

    test "a ticket outside the subtree is refused even when confirmed", ctx do
      :ok = PromotionGrants.grant(ctx.session.id, ctx.outside.id)

      assert {:rpc_error, _, _} = call(ctx.scope, "ticket_promote", %{"id" => ctx.outside.id})
      assert reload(ctx.outside).state == :backlog
    end

    test "the epic itself is not a child", ctx do
      :ok = PromotionGrants.grant(ctx.session.id, ctx.epic.id)

      assert {:rpc_error, _, _} = call(ctx.scope, "ticket_promote", %{"id" => ctx.epic.id})
    end

    test "an already queued child is a no-op that needs none", ctx do
      put_state!(ctx.child, :queued)
      assert {:ok, _} = call(ctx.scope, "ticket_promote", %{"id" => ctx.child.id})
    end

    test "the deprecated alias is held to the same rule", ctx do
      assert {:rpc_error, _, _} = call(ctx.scope, "task_promote", %{"id" => ctx.child.id})
    end
  end
end
