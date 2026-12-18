defmodule Archeto.Worker.ReviewGatePreemptedReviewerTest do
  @moduledoc """
  bd-2coa59: a reviewer whose pod is preempted before its worker starts never ran, so the
  gate asks again (like implement and fix rounds), records no round for the refused attempt,
  and parks naming preemption only once the budget is spent. Any other refusal parks as before.
  """

  use Archeto.DataCase, async: false

  import ExUnit.CaptureLog
  import Archeto.LifecycleFixtures, only: [put_state!: 2]

  alias Archeto.CircuitBreaker
  alias Archeto.Tasks.{Issue, Workspace}
  alias Archeto.Worker
  alias Archeto.Worker.{ClaudeSession, PrivateClone, ReviewGate}

  @two_rounds Path.expand("../../fixtures/review_two_rounds.sh", __DIR__)
  @revise_commit Path.expand("../../fixtures/revise_commit.sh", __DIR__)
  @revise_hang Path.expand("../../fixtures/revise_hang.sh", __DIR__)

  setup do
    CircuitBreaker.reset_all()
    on_exit(&CircuitBreaker.reset_all/0)

    tmp = Path.join(System.tmp_dir!(), "rg-preempt-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    repo = init_repo(tmp)
    put_app_env(:archeto, :worktree_root, Path.join(tmp, "worktrees"))
    put_app_env(:archeto, :repo_paths, %{"trib/repo" => repo})
    on_exit(fn -> File.rm_rf(tmp) end)

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "rg-preempt-#{System.unique_integer([:positive])}",
        prefix: "rp",
        config: %{"review" => %{"required" => true, "require_ci_green" => false}}
      })

    %{repo: repo, tmp: tmp, ws: ws}
  end

  @preempted {:worker_session_failed,
              {:remote_placement_failed,
               {:refused, "startup_failed",
                "the pod ended before its worker started (preempted): default-scheduler: preempting to accommodate a higher priority pod"}}}

  test "a preempted reviewer spawn is retried and the later spawn runs, with no round recorded",
       ctx do
    {start, calls} = stub_start([{:error, @preempted}])
    rig = rig(ctx, "feature/rp-1")

    log =
      capture_log(fn ->
        gate = start_gate(rig, ctx, session_start: start, fix_refusal_max_retries: 2)
        wait_until(fn -> calls_made(calls) >= 2 and live_reviewer?(gate) end)
        assert :sys.get_state(gate).phase in [:reviewing, :revising]
        stop_gate(gate)
      end)

    assert log =~ "reviewer start refused"
    assert log =~ "retrying 1/2"
    refute Enum.any?(rounds(rig), &(&1.findings =~ "could not spawn"))
  end

  test "parks naming preemption once the retry budget is spent", ctx do
    {start, calls} = stub_start(List.duplicate({:error, @preempted}, 5))
    rig = rig(ctx, "feature/rp-2")

    capture_log(fn ->
      gate = start_gate(rig, ctx, session_start: start, fix_refusal_max_retries: 1)
      ref = Process.monitor(gate)
      assert_receive {:DOWN, ^ref, :process, ^gate, _}, Archeto.Test.Timing.scale(10_000)
    end)

    assert calls_made(calls) == 2
    assert Enum.any?(rounds(rig), &(&1.findings =~ "preempted"))
  end

  test "a refusal that is not preemption parks without retrying", ctx do
    other =
      {:worker_session_failed,
       {:remote_placement_failed, {:refused, "startup_failed", "image pull failed"}}}

    {start, calls} = stub_start([{:error, other}])
    rig = rig(ctx, "feature/rp-3")

    capture_log(fn ->
      gate = start_gate(rig, ctx, session_start: start, fix_refusal_max_retries: 2)
      ref = Process.monitor(gate)
      assert_receive {:DOWN, ^ref, :process, ^gate, _}, Archeto.Test.Timing.scale(10_000)
    end)

    assert calls_made(calls) == 1
    assert [%{findings: f}] = rounds(rig)
    refute f =~ "preempted"
  end

  test "a preempted re-review spawn (round 2) is retried and the review continues", ctx do
    {start, calls} = stub_start([:real, :real, {:error, @preempted}])
    rig = rig(ctx, "feature/rp-4")

    log =
      capture_log(fn ->
        gate =
          start_gate(rig, ctx,
            session_start: start,
            fix_refusal_max_retries: 2,
            revise_command: [@revise_commit]
          )

        wait_until(fn -> calls_made(calls) >= 4 end)
        stop_gate(gate)
      end)

    assert log =~ "retrying 1/2"
    refute Enum.any?(rounds(rig), &(&1.findings =~ "could not spawn"))
  end

  test "round 2 parks naming preemption once the budget is spent, recording one round", ctx do
    {start, calls} = stub_start([:real, :real | List.duplicate({:error, @preempted}, 5)])
    rig = rig(ctx, "feature/rp-5")

    capture_log(fn ->
      gate =
        start_gate(rig, ctx,
          session_start: start,
          fix_refusal_max_retries: 1,
          revise_command: [@revise_commit]
        )

      ref = Process.monitor(gate)
      assert_receive {:DOWN, ^ref, :process, ^gate, _}, Archeto.Test.Timing.scale(15_000)
    end)

    assert calls_made(calls) == 4
    spawn_rounds = Enum.filter(rounds(rig), &(&1.findings =~ "preempted"))
    assert [_one] = spawn_rounds
  end

  defp rounds(rig),
    do: Archeto.ReviewGate.Round |> Ash.read!() |> Enum.filter(&(&1.task_id == rig.task.id))

  defp live_reviewer?(gate) do
    case :sys.get_state(gate) do
      %{current_id: id} when is_binary(id) -> Worker.whereis(id) != nil
      _ -> false
    end
  end

  # ---- helpers -----------------------------------------------------------

  # Each scripted result is returned in turn
  # and, once the script is spent, the real start runs.
  defp stub_start(script) do
    {:ok, agent} = Agent.start_link(fn -> %{n: 0, script: script} end)

    start = fn opts ->
      step =
        Agent.get_and_update(agent, fn %{n: n, script: s} = st ->
          cond do
            s == [] -> {:real, %{st | n: n + 1}}
            true -> {hd(s), %{st | n: n + 1, script: tl(s)}}
          end
        end)

      if step == :real, do: ClaudeSession.start(opts), else: step
    end

    {start, agent}
  end

  defp calls_made(agent), do: Agent.get(agent, & &1.n)

  defp stop_gate(gate) do
    ref = Process.monitor(gate)

    try do
      GenServer.stop(gate, :normal)
    catch
      :exit, _ -> :ok
    end

    assert_receive {:DOWN, ^ref, :process, ^gate, _}, Archeto.Test.Timing.scale(5_000)
  end

  defp git(args, repo), do: System.cmd("git", ["-C", repo | args], stderr_to_stdout: true)
  defp git!(args, repo), do: {_, 0} = git(args, repo)

  defp init_repo(dir) do
    repo = Path.join(dir, "repo")
    bare = Path.join(dir, "origin.git")
    File.mkdir_p!(repo)
    {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", repo])
    git!(["config", "user.email", "repo@example.com"], repo)
    git!(["config", "user.name", "Repo"], repo)
    git!(["config", "commit.gpgsign", "false"], repo)
    File.write!(Path.join(repo, "README.md"), "seed\n")
    git!(["add", "README.md"], repo)
    git!(["commit", "-q", "-m", "seed"], repo)
    {_, 0} = System.cmd("git", ["clone", "--bare", "-q", repo, bare])
    git!(["remote", "add", "origin", bare], repo)
    git!(["fetch", "-q", "origin"], repo)
    repo
  end

  defp rig(ctx, branch) do
    {:ok, task} =
      Ash.create(Issue, %{
        title: "refused fix round",
        workspace_id: ctx.ws.id,
        issue_type: :feature
      })

    task = put_state!(task, :active)

    git!(["checkout", "-q", "-b", branch], ctx.repo)
    File.write!(Path.join(ctx.repo, "feature.txt"), "worker work\n")
    git!(["add", "feature.txt"], ctx.repo)
    git!(["commit", "-q", "-m", "feature work"], ctx.repo)
    git!(["push", "-q", "origin", branch], ctx.repo)
    git!(["checkout", "-q", "main"], ctx.repo)

    {:ok, wt} = PrivateClone.attach(ctx.repo, branch, "main")
    git!(["config", "commit.gpgsign", "false"], wt)
    git!(["fetch", "-q", "origin", branch], wt)
    git!(["branch", "-q", "--set-upstream-to=origin/" <> branch, branch], wt)

    {:ok, author} =
      Worker.start(
        task_id: task.id,
        repo: "trib/repo",
        workspace_id: ctx.ws.id,
        meta: %{
          branch: branch,
          repo_path: ctx.repo,
          worktree_path: wt,
          target_branch: "main",
          merge_title: "Merge #{task.id}",
          review_required: true,
          review_spawn: false
        }
      )

    on_exit(fn -> Archeto.Test.ProcessCleanup.stop(author, :normal) end)
    :ok = Worker.advance(author, :claude)
    send(author, {:__claude_session_done__, "arb done"})

    wait_until(fn ->
      match?(%{state: :waiting, waiting_on: :review_gate}, Worker.state(author))
    end)

    %{task: task, branch: branch, wt: wt, author: author}
  end

  defp start_gate(rig, ctx, opts) do
    {:ok, gate} =
      ReviewGate.start(
        Keyword.merge(
          [
            author: rig.author,
            task_id: rig.task.id,
            workspace_id: ctx.ws.id,
            repo: "trib/repo",
            worktree_path: rig.wt,
            branch: rig.branch,
            target_branch: "main",
            timeout_ms: 15_000,
            command: [@two_rounds, Path.join(ctx.tmp, "marker-#{rig.task.id}"), rig.branch],
            command_provider: "claude",
            revise_command: [@revise_hang],
            rounds: 2
          ],
          opts
        )
      )

    gate
  end

  defp wait_until(fun, timeout \\ 8_000) do
    deadline = System.monotonic_time(:millisecond) + Archeto.Test.Timing.scale(timeout)
    do_wait(fun, deadline)
  end

  defp do_wait(fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("condition not met within timeout")

      true ->
        Process.sleep(20)
        do_wait(fun, deadline)
    end
  end
end
