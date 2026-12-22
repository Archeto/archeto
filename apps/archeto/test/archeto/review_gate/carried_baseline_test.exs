defmodule Archeto.ReviewGate.CarriedBaselineTest do
  @moduledoc """
  bd-bbep5l — a ruled or approved head that a forge sync moves (H0 → H1 → H2)
  keeps its ruling / APPROVE on every path that would otherwise start a review:
  the awaiting_review timeout auto-resume (`Archeto.Worker.Dispatch`) and the
  restart recovery sweeps (`ReviewGate.rearm_pass/2`, `rearm_ci_wait/2`).

  Real git throughout: the sync happens in a separate "forge" clone, so the
  task's own worktree stays on the head it pushed, exactly as after an
  `update_branch`.
  """
  # async: false — the singleton Worker registry, the named StubMerger agent and
  # VM-global app env (:worktree_root / :repo_paths).
  use Archeto.DataCase, async: false

  import Archeto.LifecycleFixtures, only: [put_state!: 2]
  import Archeto.Test.GitFixture

  alias Archeto.ReviewGate.{BaselineCarry, Resolutions, Round, RoundsReport}
  alias Archeto.Tasks.{Issue, PullRequest, Workspace}
  alias Archeto.Test.{ProcessCleanup, StubMerger}
  alias Archeto.Worker
  alias Archeto.Worker.{Dispatch, ReviewGate, Watchdog}
  alias Archeto.Workflows.MergeQueue.AutoResumeDispatcher

  @ref "!cb1"

  setup do
    StubMerger.reset()

    fx = forge_and_checkout()
    worktree_root = Path.join(fx.root, "worktrees")
    File.mkdir_p!(worktree_root)

    put_app_env(:archeto, :worktree_root, worktree_root)
    put_app_env(:archeto, :repo_paths, %{"cb/repo" => fx.checkout})

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "cb-#{System.unique_integer([:positive])}",
        prefix: "cb",
        config: %{"review" => %{"required" => true}}
      })

    {:ok, fx: fx, ws: ws}
  end

  # ---- fixture ----------------------------------------------------------------

  defp stop_watchdog(task_id) do
    case Watchdog.whereis(task_id) do
      nil -> :ok
      pid -> ProcessCleanup.stop(pid, :normal)
    end
  end

  # A Merging ticket whose implementer dispatched on a real worktree, committed
  # and pushed: the head (H0) is what a ruling or an APPROVE is recorded on.
  defp pushed_ticket(ws) do
    {:ok, task} = Ash.create(Issue, %{title: "carried baseline", workspace_id: ws.id})

    {:ok, first} = Dispatch.dispatch(task.id, force: true, repo: "cb/repo", start_driver: false)
    on_exit(fn -> ProcessCleanup.stop(first.worker_pid) end)
    on_exit(fn -> stop_watchdog(task.id) end)

    branch = git!(first.worktree_path, ["rev-parse", "--abbrev-ref", "HEAD"])
    head = commit!(first.worktree_path, %{"lib/widget.ex" => "w1\nw2\n"}, "feature work")
    git!(first.worktree_path, ["push", "-q", "origin", branch])

    :ok = Worker.stop(first.worker_pid)
    {:ok, _} = Issue.pr_opened(task.id, @ref)

    %{task: task, branch: branch, worktree: first.worktree_path, h0: head}
  end

  defp merging_lane(ctx) do
    lane =
      PullRequest.lane(
        adapter: StubMerger,
        via_review_gate: true,
        interval_ms: 60_000,
        initial_delay_ms: 60_000
      )

    Ash.update!(Ash.get!(Issue, ctx.task.id), %{merge_watch: lane}, action: :record_merge_watch)
    ctx
  end

  defp round!(ctx, verdict) do
    {:ok, _} =
      Ash.create(Round, %{
        task_id: ctx.task.id,
        round: 1,
        role: :review,
        verdict: verdict,
        findings: if(verdict == :approve, do: "", else: "[high] a.ex:1 needs a macOS run"),
        finding_count: if(verdict == :approve, do: 0, else: 1)
      })

    ctx
  end

  defp stamp!(ctx, sha) do
    Ash.update!(Ash.get!(Issue, ctx.task.id), %{last_reviewed_sha: sha})
    ctx
  end

  defp ruled(ctx) do
    round!(ctx, :request_changes)

    {:ok, _} =
      Resolutions.record(
        %{
          task_id: ctx.task.id,
          decision: :amend,
          reasoning: "the macOS run is a premerge step",
          head_sha: ctx.h0,
          actor: "coordinator"
        },
        resume: false
      )

    stamp!(ctx, ctx.h0)
  end

  defp approved(ctx), do: ctx |> round!(:approve) |> stamp!(ctx.h0)

  # A forge-side `update_branch`: main moves, then main is merged into the branch
  # in a clone the task's worktree never hears from.
  defp forge_sync!(fx, branch, file) do
    git!(fx.seed, ["fetch", "-q", "origin"])
    git!(fx.seed, ["checkout", "-q", "main"])
    git!(fx.seed, ["reset", "-q", "--hard", "origin/main"])
    commit!(fx.seed, %{file => "moved\n"}, "main moves")
    git!(fx.seed, ["push", "-q", "origin", "main"])
    git!(fx.seed, ["checkout", "-q", "-B", branch, "origin/#{branch}"])
    git!(fx.seed, ["merge", "-q", "--no-ff", "--no-edit", "main"])
    git!(fx.seed, ["push", "-q", "origin", branch])
    git!(fx.seed, ["rev-parse", "HEAD"])
  end

  # A commit on the branch nobody reviewed.
  defp forge_commit!(fx, branch) do
    git!(fx.seed, ["fetch", "-q", "origin"])
    git!(fx.seed, ["checkout", "-q", "-B", branch, "origin/#{branch}"])
    sha = commit!(fx.seed, %{"lib/evil.ex" => "x\n"}, "extra")
    git!(fx.seed, ["push", "-q", "origin", branch])
    sha
  end

  defp resume!(ctx),
    do:
      AutoResumeDispatcher.resume(%{
        task_id: ctx.task.id,
        attempt: 1,
        claude_command: ["sleep", "2"]
      })

  defp assert_no_reviewer(task_id) do
    assert Worker.whereis(task_id) == nil
    assert Worker.whereis(ReviewGate.reviewer_task_id(task_id)) == nil
    assert Registry.lookup(Archeto.Worker.GateRegistry, task_id) == []
  end

  defp reviewed_sha(ctx), do: Ash.get!(Issue, ctx.task.id).last_reviewed_sha

  # ---- the awaiting_review timeout auto-resume ----------------------------------

  describe "the awaiting_review timeout auto-resume" do
    test "keeps a ruling carried to H1 on a newer pure-sync head H2, dispatching nobody",
         %{fx: fx, ws: ws} do
      ctx = ws |> pushed_ticket() |> ruled() |> merging_lane()
      h1 = forge_sync!(fx, ctx.branch, "lib/one.ex")

      assert {:carried, :ruling, _} =
               BaselineCarry.carry(%{
                 task_id: ctx.task.id,
                 from: ctx.h0,
                 to: h1,
                 repo_path: ctx.worktree,
                 base: "main"
               })

      h2 = forge_sync!(fx, ctx.branch, "lib/two.ex")

      assert {:ok, %{ruling_resumed: _}} = resume!(ctx)

      assert_no_reviewer(ctx.task.id)
      assert reviewed_sha(ctx) == h2

      report = RoundsReport.build(ctx.task.id)
      assert [_, carry] = report.carries
      assert {carry.baseline, carry.from_sha, carry.head_sha} == {"ruling", h1, h2}
      assert carry.proof =~ "merge-tree"
      assert List.last(report.resolutions).head_sha == h2
    end

    test "carries a ruling on H0 straight to the pure-sync head the forge holds",
         %{fx: fx, ws: ws} do
      ctx = ws |> pushed_ticket() |> ruled() |> merging_lane()
      h1 = forge_sync!(fx, ctx.branch, "lib/one.ex")

      assert {:ok, %{ruling_resumed: _}} = resume!(ctx)

      assert_no_reviewer(ctx.task.id)
      assert reviewed_sha(ctx) == h1
      assert [%{baseline: "ruling"}] = RoundsReport.build(ctx.task.id).carries
    end

    test "keeps an APPROVE on a pure-sync head, dispatching nobody", %{fx: fx, ws: ws} do
      ctx = ws |> pushed_ticket() |> approved() |> merging_lane()
      h1 = forge_sync!(fx, ctx.branch, "lib/one.ex")

      assert {:ok, %{ruling_resumed: _}} = resume!(ctx)

      assert_no_reviewer(ctx.task.id)
      assert reviewed_sha(ctx) == h1
      assert [%{baseline: "approval"}] = RoundsReport.build(ctx.task.id).carries
    end

    test "still dispatches when the forge head carries a new commit", %{fx: fx, ws: ws} do
      ctx = ws |> pushed_ticket() |> approved() |> merging_lane()
      forge_commit!(fx, ctx.branch)

      assert {:ok, %{worker_pid: pid}} = resume!(ctx)
      on_exit(fn -> ProcessCleanup.stop(pid) end)

      assert reviewed_sha(ctx) == ctx.h0
      assert RoundsReport.build(ctx.task.id).carries == []
    end

    test "still dispatches when the sync merge carries a resolution hunk", %{fx: fx, ws: ws} do
      ctx = ws |> pushed_ticket() |> approved() |> merging_lane()
      forge_sync!(fx, ctx.branch, "lib/one.ex")
      File.write!(Path.join(fx.seed, "lib/widget.ex"), "w1\nhand edited\n")
      git!(fx.seed, ["commit", "-q", "-a", "--amend", "--no-edit"])
      git!(fx.seed, ["push", "-q", "--force", "origin", ctx.branch])

      assert {:ok, %{worker_pid: pid}} = resume!(ctx)
      on_exit(fn -> ProcessCleanup.stop(pid) end)

      assert reviewed_sha(ctx) == ctx.h0
      assert RoundsReport.build(ctx.task.id).carries == []
    end

    test "still dispatches when the worktree holds an unpushed commit", %{fx: fx, ws: ws} do
      ctx = ws |> pushed_ticket() |> approved() |> merging_lane()
      forge_sync!(fx, ctx.branch, "lib/one.ex")
      commit!(ctx.worktree, %{"lib/unpushed.ex" => "u\n"}, "unpushed")

      assert {:ok, %{worker_pid: pid}} = resume!(ctx)
      on_exit(fn -> ProcessCleanup.stop(pid) end)
    end
  end

  # ---- restart recovery ---------------------------------------------------------

  # An In-progress ticket with the gate's round state on the row, as a server
  # stop mid-pass leaves it.
  defp interrupted(ctx, marker) do
    put_state!(Ash.get!(Issue, ctx.task.id), :active)

    :ok =
      PullRequest.record_review_gate(
        ctx.task.id,
        Map.merge(
          %{
            branch: ctx.branch,
            worktree_path: ctx.worktree,
            target_branch: "main",
            repo: "cb/repo",
            pr_ref: @ref,
            merge_opts: %{
              adapter: Atom.to_string(StubMerger),
              workspace_id: ctx.task.workspace_id,
              interval_ms: 60_000,
              initial_delay_ms: 60_000
            }
          },
          marker
        )
      )

    ctx
  end

  @pass_marker %{
    pass: %{"phase" => "reviewing", "round" => 2, "pass_id" => "x#review#v2"}
  }

  describe "restart recovery" do
    test "rearm_pass keeps the ruling on a pure-sync head instead of re-reviewing",
         %{fx: fx, ws: ws} do
      ctx = ws |> pushed_ticket() |> ruled() |> interrupted(@pass_marker)
      h1 = forge_sync!(fx, ctx.branch, "lib/one.ex")

      assert {:ok, {:baseline_covers_head, _}} = ReviewGate.rearm_pass(ctx.task.id)

      assert_no_reviewer(ctx.task.id)
      assert reviewed_sha(ctx) == h1
      assert Ash.get!(Issue, ctx.task.id).state == :merging
      assert [%{baseline: "ruling"}] = RoundsReport.build(ctx.task.id).carries
      assert Ash.get!(Issue, ctx.task.id).review_gate_state["pass"] == nil
    end

    test "rearm_ci_wait keeps the APPROVE on a pure-sync head instead of re-reviewing",
         %{fx: fx, ws: ws} do
      marker = %{ci_wait: %{"sha" => String.duplicate("a", 40), "round" => 2}}
      ctx = ws |> pushed_ticket() |> approved() |> interrupted(marker)
      h1 = forge_sync!(fx, ctx.branch, "lib/one.ex")

      assert {:ok, {:baseline_covers_head, _}} = ReviewGate.rearm_ci_wait(ctx.task.id)

      assert_no_reviewer(ctx.task.id)
      assert reviewed_sha(ctx) == h1
      assert [%{baseline: "approval"}] = RoundsReport.build(ctx.task.id).carries
      assert Ash.get!(Issue, ctx.task.id).review_gate_state["ci_wait"] == nil
    end

    test "the restart resume sweep keeps the ruling on a pure-sync head", %{fx: fx, ws: ws} do
      ctx = ws |> pushed_ticket() |> ruled() |> merging_lane()
      h1 = forge_sync!(fx, ctx.branch, "lib/one.ex")

      assert {:ok, %{ruling_resumed: _}} =
               Archeto.Workers.Reconciler.default_resume(Ash.get!(Issue, ctx.task.id))

      assert_no_reviewer(ctx.task.id)
      assert reviewed_sha(ctx) == h1
      assert [%{baseline: "ruling"}] = RoundsReport.build(ctx.task.id).carries
    end

    test "rearm_pass still re-reviews a head with a new commit", %{fx: fx, ws: ws} do
      ctx = ws |> pushed_ticket() |> ruled() |> interrupted(@pass_marker)
      forge_commit!(fx, ctx.branch)
      git!(ctx.worktree, ["pull", "-q", "--ff-only", "origin", ctx.branch])

      assert {:ok, gate} = ReviewGate.rearm_pass(ctx.task.id, command: ["sleep", "2"])
      assert is_pid(gate)
      on_exit(fn -> ProcessCleanup.stop(gate) end)
      assert RoundsReport.build(ctx.task.id).carries == []
    end
  end
end
