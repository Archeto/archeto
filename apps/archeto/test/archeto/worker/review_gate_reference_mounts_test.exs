defmodule Archeto.Worker.ReviewGateReferenceMountsTest do
  @moduledoc """
  bd-6hu632: the gate's reviewer and fix-round passes mount the commits the
  implementer's dispatch pinned, even after the ref has moved.
  """
  use Archeto.DataCase, async: false

  require Ash.Query

  import ExUnit.CaptureLog
  import Archeto.LifecycleFixtures, only: [put_state!: 2]

  alias Archeto.Tasks.{Issue, PullRequest, Workspace}
  alias Archeto.Test.{GitFixture, ResumeSlotFixture, Timing}
  alias Archeto.Worker
  alias Archeto.Worker.{ClaudeSession, PrivateClone}
  alias Archeto.Worker.ReferenceMounts
  alias Archeto.Worker.ReviewGate
  alias Archeto.Worker.RunReferences
  alias Archeto.Workers.Run

  @repo ResumeSlotFixture.repo()
  @two_rounds Path.expand("../../fixtures/review_two_rounds.sh", __DIR__)
  @revise_hang Path.expand("../../fixtures/revise_hang.sh", __DIR__)

  setup do
    sandbox = ResumeSlotFixture.setup_repo!()

    %{origin: origin, clone: clone} =
      GitFixture.origin_and_clone(%{"README.md" => "spec\n", "plans/a.md" => "plan\n"})

    repo_paths = %{@repo => sandbox.repo, "specs" => clone}
    Application.put_env(:archeto, :repo_paths, repo_paths)

    n = System.unique_integer([:positive])

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "rgref-#{n}",
        prefix: "rg#{n}",
        config: %{"repo_paths" => repo_paths}
      })

    task =
      Ash.create!(Issue, %{
        title: "t",
        workspace_id: ws.id,
        repo: @repo,
        reference_repos: [%{"repo" => "specs", "ref" => "main"}]
      })

    # The mounts are read-only trees and no worker runs here to remove them.
    on_exit(fn ->
      for suffix <- ["#r1", "#impl1"], do: ReferenceMounts.remove(task.id <> suffix)
    end)

    {:ok, ws: ws, task: task, origin: origin, worktree: sandbox.repo, sandbox: sandbox}
  end

  # What a fresh dispatch leaves on the ticket.
  defp pin!(task) do
    {:ok, mounts} = RunReferences.resolve(task)
    :ok = RunReferences.record(task.id, mounts)
    [%{sha: sha}] = mounts
    sha
  end

  defp state(ctx, pass_id) do
    %{
      task_id: ctx.task.id,
      pass_id: pass_id,
      workspace_id: ctx.ws.id,
      repo: @repo,
      worktree_path: ctx.worktree,
      branch: "feature/x",
      target_branch: "main",
      review_checkout: nil,
      reviewer_provider: nil,
      reviewer_selection: nil,
      review_node: :local,
      fix_node: nil,
      timeout_ms: 60_000,
      round: 1
    }
  end

  # Answers the `Worker.report/3` calls a session build makes.
  defp report_sink, do: spawn_link(&report_loop/0)

  defp report_loop do
    receive do
      {:"$gen_call", from, _msg} ->
        GenServer.reply(from, :ok)
        report_loop()
    end
  end

  defp build(ctx, role, pass_id) do
    revision = if role == :implementer, do: {:claude, nil, nil}

    ReviewGate.build_session_opts(
      state(ctx, pass_id),
      report_sink(),
      role,
      "do the pass",
      nil,
      revision
    )
  end

  defp settings(opts) do
    argv = Keyword.fetch!(opts, :command)
    index = Enum.find_index(argv, &(&1 == "--settings"))
    argv |> Enum.at(index + 1) |> Jason.decode!()
  end

  for {role, suffix} <- [reviewer: "#r1", implementer: "#impl1"] do
    test "the #{role} pass mounts the implementer's commit after the ref moved", ctx do
      sha = pin!(ctx.task)
      GitFixture.commit!(ctx.origin, %{"later.md" => "later\n"}, "later")

      pass_id = ctx.task.id <> unquote(suffix)
      assert {:ok, opts} = build(ctx, unquote(role), pass_id)

      dir = Path.join(ReferenceMounts.scope_dir(pass_id), "0-specs")
      assert File.read!(Path.join(dir, "plans/a.md")) == "plan\n"
      refute File.exists?(Path.join(dir, "later.md"))

      assert opts[:prompt] =~ dir
      assert opts[:prompt] =~ String.slice(sha, 0, 12)
      assert dir in settings(opts)["permissions"]["additionalDirectories"]
      assert "Edit(/#{dir}/**)" in settings(opts)["permissions"]["deny"]
      refute "--add-dir" in opts[:command]
    end
  end

  test "a ticket with no pinned references gets the pass it got before", ctx do
    assert {:ok, opts} = build(ctx, :reviewer, ctx.task.id <> "#r1")

    refute File.exists?(ReferenceMounts.root())
    assert opts[:prompt] == "do the pass"
    refute Map.has_key?(settings(opts)["permissions"], "additionalDirectories")
  end

  test "a pass whose pinned repo is gone is refused rather than run without it", ctx do
    pin!(ctx.task)
    Application.put_env(:archeto, :repo_paths, %{@repo => ctx.worktree})

    Ash.update!(Ash.get!(Workspace, ctx.ws.id), %{
      config: %{"repo_paths" => %{@repo => ctx.worktree}}
    })

    assert {:error, {:reference_repo_unknown, "specs"}} =
             build(ctx, :reviewer, ctx.task.id <> "#r1")
  end

  test "the pins are not re-read from the ticket's reference_repos", ctx do
    sha = pin!(ctx.task)
    Ash.update!(Ash.get!(Issue, ctx.task.id), %{reference_repos: []})
    :ok = PullRequest.record_review_gate(ctx.task.id, %{"unrelated" => true})

    assert [%{sha: ^sha}] = RunReferences.pinned(ctx.task.id <> "#r2")
  end

  # A running gate, with real session options (so the passes' mounts are really
  # built) and the agent's argv swapped for a fixture script.
  describe "a running gate" do
    setup ctx do
      branch = "feature/rg-refs"
      Archeto.TestSandbox.seed_branch!(ctx.sandbox, branch)
      {:ok, wt} = PrivateClone.attach(ctx.worktree, branch, "main")

      {:ok, branch: branch, wt: wt, task: put_state!(ctx.task, :active)}
    end

    test "the fix round's run records the pins and removes its mounts when it ends", ctx do
      sha = pin!(ctx.task)
      marker = Path.join(ctx.sandbox.root, "review-marker")
      gate = start_gate(ctx, [[@two_rounds, marker, ctx.branch], [@revise_hang]])

      assert_receive {:session, 0, _reviewer}, Timing.scale(15_000)
      assert_receive {:session, 1, _implementer}, Timing.scale(15_000)
      %{current_id: impl_id} = wait_for_pass(gate, "#impl1")
      dir = ReferenceMounts.scope_dir(impl_id)
      on_exit(fn -> ReferenceMounts.remove(impl_id) end)

      assert File.dir?(dir)
      assert [%{reference_refs: [%{"sha" => ^sha}]}] = runs(impl_id)

      stop_gate(gate)
      stop_pass(impl_id)
      refute File.exists?(dir)
    end

    test "with no dispatch before it, pins once for the ticket and the reviewer's run", ctx do
      gate = start_gate(ctx, [[@revise_hang]])

      assert_receive {:session, 0, opts}, Timing.scale(15_000)
      %{current_id: review_id} = wait_for_pass(gate, "#review")
      on_exit(fn -> ReferenceMounts.remove(review_id) end)

      assert [%{sha: sha}] = RunReferences.pinned(ctx.task.id)
      assert [%{reference_refs: [%{"sha" => ^sha}]}] = runs(review_id)

      dir = Path.join(ReferenceMounts.scope_dir(review_id), "0-specs")
      assert File.read!(Path.join(dir, "plans/a.md")) == "plan\n"
      assert opts[:prompt] =~ dir

      stop_gate(gate)
      stop_pass(review_id)
    end

    test "parks without running a pass when the references cannot be resolved", ctx do
      Ash.update!(Ash.get!(Issue, ctx.task.id), %{
        reference_repos: [%{"repo" => "specs", "ref" => "no-such-branch"}]
      })

      log =
        capture_log(fn ->
          gate = start_gate(ctx, [])
          ref = Process.monitor(gate)
          assert_receive {:DOWN, ^ref, :process, ^gate, _}, Timing.scale(15_000)
        end)

      refute_received {:session, _, _}
      assert Ash.get!(Issue, ctx.task.id).attention_cause == :reviewer_failed
      assert log =~ "could not fetch the reference repo"
    end

    test "with no dispatch before it, a reviewer placed on a node carries the mounts", ctx do
      Ash.update!(Ash.get!(Workspace, ctx.ws.id), %{
        config: %{
          "repo_paths" => ctx.ws.config["repo_paths"],
          "worker" => %{"placement" => "prefer_remote"},
          "agent" => %{
            "security" => %{"repos" => %{@repo => %{"sandbox" => %{"backend" => "podman"}}}}
          }
        }
      })

      node = %{
        id: "node-a",
        name: "a",
        state: :online,
        health: :ready,
        labels: [],
        workspace_ids: [],
        live: 0,
        max: 2
      }

      gate = start_gate(ctx, [], placement_opts: [nodes: [node], remote_available?: true])

      assert_receive {:session, 0, opts}, Timing.scale(15_000)
      assert %{id: "node-a"} = opts[:node]
      assert [dir] = opts[:security].reference_paths
      assert [%{mount_path: ^dir, name: "0-specs"}] = opts[:security].references
      assert File.read!(Path.join(dir, "plans/a.md")) == "plan\n"

      stop_gate(gate)
    end
  end

  # `commands` are the argv of the gate's sessions, in the order they start; each
  # start reports `{:session, n, opts}` to the test.
  defp start_gate(ctx, commands, extra \\ []) do
    test = self()
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    start = fn opts ->
      n = Agent.get_and_update(counter, &{&1, &1 + 1})
      send(test, {:session, n, opts})

      ClaudeSession.start(Keyword.put(opts, :command, Enum.at(commands, n, [@revise_hang])))
    end

    {:ok, gate} =
      ReviewGate.start(
        [
          author: nil,
          task_id: ctx.task.id,
          workspace_id: ctx.ws.id,
          repo: @repo,
          worktree_path: ctx.wt,
          branch: ctx.branch,
          target_branch: "main",
          timeout_ms: 30_000,
          rounds: 2,
          session_start: start
        ] ++ extra
      )

    on_exit(fn -> Archeto.Test.ProcessCleanup.stop(gate, :normal) end)
    gate
  end

  # The gate's state once the pass whose id holds `marker` is up: the gate is
  # busy while it starts one, so the state read after is the one it left.
  defp wait_for_pass(gate, marker) do
    state = :sys.get_state(gate)
    assert state.current_id =~ marker
    state
  end

  defp stop_gate(gate) do
    ref = Process.monitor(gate)
    GenServer.stop(gate, :normal)
    assert_receive {:DOWN, ^ref, :process, ^gate, _}, Timing.scale(5_000)
  end

  defp stop_pass(id) do
    case Worker.whereis(id) do
      nil ->
        :ok

      pid ->
        ref = Process.monitor(pid)
        Worker.stop(pid, :normal)
        assert_receive {:DOWN, ^ref, :process, ^pid, _}, Timing.scale(5_000)
    end
  end

  defp runs(id), do: Run |> Ash.Query.filter(task_id == ^id) |> Ash.read!()
end
