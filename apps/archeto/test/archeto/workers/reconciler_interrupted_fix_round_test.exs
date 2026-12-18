defmodule Archeto.Workers.ReconcilerInterruptedFixRoundTest do
  @moduledoc """
  A ReviewGate fix round (`<ticket>#review#impl<N>`) the server stop cut off is
  its own run, with its own task id, so the ticket's *author* run looks like it
  finished normally. The review-pass sweep used to read only the author's runs:
  it judged the pass "not interrupted", cleared the marker, and the resume sweep
  then skipped the ticket too (it has a PR, its author run ended cleanly). The
  ticket sat In progress holding a slot with no run (bd-7n30mb, bd-6pv63n).
  """

  use Archeto.DataCase, async: false

  import Archeto.LifecycleFixtures, only: [put_state!: 2]

  alias Archeto.Tasks.{Issue, Workspace}
  alias Archeto.Worker.ReviewPass
  alias Archeto.Workers.{Reconciler, Run}

  setup do
    {:ok, ws} =
      Ash.create(Workspace, %{name: "ifr-#{System.unique_integer([:positive])}", prefix: "ifr"})

    {:ok, task} =
      Ash.create(Issue, %{title: "fix round", workspace_id: ws.id, issue_type: :feature})

    task = put_state!(task, :active)

    {:ok, task: task, ws: ws}
  end

  defp run!(ctx, task_id, attrs) do
    Ash.create!(
      Run,
      Map.merge(
        %{
          task_id: task_id,
          base_task_id: ctx.task.id,
          repo: "arbiter",
          workspace_id: ctx.ws.id,
          state: :finished,
          started_at: DateTime.utc_now(),
          output_lines: []
        },
        attrs
      )
    )
  end

  defp mark_fix_round(ctx) do
    pass_id = ctx.task.id <> "#review#impl1"

    :ok =
      ReviewPass.put(ctx.task.id, %{
        phase: "revising",
        round: 1,
        pass_id: pass_id,
        fix_round_attempt: 0,
        head_sha: "abc",
        base_sha: "def",
        thread: [],
        open_findings: []
      })

    pass_id
  end

  defp marker(ctx), do: ReviewPass.stored(Ash.get!(Issue, ctx.task.id))

  test "a fix round cut off by a restart is re-armed, though the author's run ended cleanly",
       ctx do
    run!(ctx, ctx.task.id, %{role: "base", kind: :implement, outcome: :succeeded})
    pass_id = mark_fix_round(ctx)

    run!(ctx, pass_id, %{
      role: "impl",
      kind: :implement,
      outcome: :interrupted,
      failure_reason: "server shutdown"
    })

    me = self()

    rearm = fn issue ->
      send(me, {:rearmed, issue.id})
      {:ok, self()}
    end

    assert {:ok, %{restarted: [entry]}} = Reconciler.reconcile_review_passes(rearm_fun: rearm)
    assert entry.task_id == ctx.task.id
    assert entry.phase == :revising
    assert_received {:rearmed, id}
    assert id == ctx.task.id
  end

  test "a fix round that ended on its own terms is not re-armed", ctx do
    run!(ctx, ctx.task.id, %{role: "base", kind: :implement, outcome: :succeeded})
    pass_id = mark_fix_round(ctx)
    run!(ctx, pass_id, %{role: "impl", kind: :implement, outcome: :succeeded})

    rearm = fn _ -> flunk("a completed fix round must not be re-armed") end

    assert {:ok, %{restarted: [], not_restarted: [%{reason: :not_interrupted}]}} =
             Reconciler.reconcile_review_passes(rearm_fun: rearm)
  end

  test "a cut-off fix round that cannot be re-armed is surfaced to the coordinator with a cause",
       ctx do
    run!(ctx, ctx.task.id, %{role: "base", kind: :implement, outcome: :succeeded})
    pass_id = mark_fix_round(ctx)

    run!(ctx, pass_id, %{
      role: "impl",
      kind: :implement,
      outcome: :interrupted,
      failure_reason: "server shutdown"
    })

    assert {:ok, %{not_restarted: [%{task_id: task_id, reason: :no_worktree}]}} =
             Reconciler.reconcile_review_passes(rearm_fun: fn _ -> {:error, :no_worktree} end)

    assert task_id == ctx.task.id
    assert marker(ctx) == nil

    issue = Ash.get!(Issue, ctx.task.id)
    assert issue.attention_cause != nil
  end
end
