defmodule Archeto.Worker.ReviewGateAcceptanceChecksTest.Author do
  @moduledoc "An author run that hands every call the gate makes to the test."
  use GenServer

  def start(test_pid), do: GenServer.start(__MODULE__, test_pid)

  @impl true
  def init(test_pid), do: {:ok, test_pid}

  @impl true
  def handle_call(msg, _from, test_pid) do
    send(test_pid, {:author, msg})
    {:reply, :ok, test_pid}
  end
end

defmodule Archeto.Worker.ReviewGateAcceptanceChecksTest do
  @moduledoc """
  bd-mag0uy: a ticket's command-verified acceptance items are run at the head
  under review before every reviewer round (design §4.2). A real gate, with the
  agents swapped for shell scripts and the sandboxed runner for a stand-in.
  """
  use Archeto.DataCase, async: false

  require Ash.Query

  import Archeto.LifecycleFixtures, only: [put_state!: 2]

  alias Archeto.ReviewGate.Round
  alias Archeto.Tasks.{Issue, Workspace}
  alias Archeto.Test.{OfflineFakes, ResumeSlotFixture, Timing}
  alias Archeto.Worker
  alias Archeto.Worker.{ClaudeSession, PrivateClone, ReviewGate, ReviewPass}
  alias Archeto.Worker.ReviewGateAcceptanceChecksTest.Author

  @repo ResumeSlotFixture.repo()
  @revise_hang Path.expand("../../fixtures/revise_hang.sh", __DIR__)

  @items [
    %{
      "id" => "c1",
      "text" => "the feature file exists",
      "verify" => %{"command" => "test -f feature.txt"}
    }
  ]

  setup do
    sandbox = ResumeSlotFixture.setup_repo!()

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "rgac-#{System.unique_integer([:positive])}",
        prefix: "ac",
        config: %{"repo_paths" => %{@repo => sandbox.repo}, "review" => %{"required" => true}}
      })

    branch = "feature/rg-checks"
    Archeto.TestSandbox.seed_branch!(sandbox, branch)
    {:ok, wt} = PrivateClone.attach(sandbox.repo, branch, "main")

    {:ok, ws: ws, sandbox: sandbox, branch: branch, wt: wt}
  end

  defp ticket(ctx, attrs \\ %{}) do
    attrs =
      Map.merge(
        %{title: "checked", workspace_id: ctx.ws.id, repo: @repo, acceptance_checks: @items},
        attrs
      )

    put_state!(Ash.create!(Issue, attrs), :active)
  end

  defp configure(ctx, review) do
    Ash.update!(ctx.ws, %{
      config: %{
        "repo_paths" => ctx.ws.config["repo_paths"],
        "review" => Map.merge(%{"required" => true}, review)
      }
    })
  end

  # A `check_runner` answering from `answers` in order, the last one for ever.
  defp runner(answers) do
    test = self()
    {:ok, queue} = Agent.start_link(fn -> answers end)

    fn request, _opts ->
      send(test, {:check, request})

      Agent.get_and_update(queue, fn
        [last] -> {last, [last]}
        [next | rest] -> {next, rest}
      end)
    end
  end

  defp ran(status, output \\ ""),
    do: {:ok, %{exit_status: status, output: output, duration_ms: 5, timed_out?: false}}

  defp says(lines) do
    ["sh", "-c", "printf '%s\\n' " <> Enum.map_join(lines, " ", &"'#{&1}'")]
  end

  defp approve do
    says([
      "VERDICT: APPROVE",
      "CRITERIA:",
      "- [MET] c1 — passed",
      "VERIFICATION: FULL",
      "arb done"
    ])
  end

  defp rejects(verification) do
    says([
      "VERDICT: REQUEST_CHANGES",
      "1. **High** — the feature is incomplete (feature.txt:1). Fix: finish it.",
      "CRITERIA:",
      "- [NOT MET] c1 — incomplete",
      verification,
      "arb done"
    ])
  end

  # An implementer that commits something and finishes.
  defp fix do
    [
      "sh",
      "-c",
      "echo fixed > fix.txt && git add fix.txt && " <>
        "git -c user.email=i@example.com -c user.name=I -c commit.gpgsign=false commit -qm fix && " <>
        "echo 'FIXED c1' && echo 'arb done'"
    ]
  end

  # `commands` are the argv of the gate's sessions in the order they start; each
  # start reports `{:session, n, opts}` to the test.
  defp start_gate(ctx, task, commands, extra) do
    test = self()
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    start = fn opts ->
      n = Agent.get_and_update(counter, &{&1, &1 + 1})
      send(test, {:session, n, opts})
      ClaudeSession.start(Keyword.put(opts, :command, Enum.at(commands, n, [@revise_hang])))
    end

    {:ok, author} = Author.start(test)

    {:ok, gate} =
      [
        author: author,
        task_id: task.id,
        workspace_id: ctx.ws.id,
        repo: @repo,
        worktree_path: ctx.wt,
        branch: ctx.branch,
        target_branch: "main",
        timeout_ms: 30_000,
        rounds: 2,
        check_retry_ms: [10, 10],
        local_capacity_retry_ms: 10,
        session_start: start
      ]
      |> Keyword.merge(extra)
      |> ReviewGate.start()

    on_exit(fn ->
      Archeto.Test.ProcessCleanup.stop(gate, :normal)
      Archeto.Test.ProcessCleanup.stop(author, :normal)
    end)

    gate
  end

  defp head(ctx) do
    {sha, 0} = System.cmd("git", ["-C", ctx.wt, "rev-parse", "HEAD"])
    String.trim(sha)
  end

  defp rounds(task) do
    Round
    |> Ash.Query.filter(task_id == ^task.id)
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.read!()
  end

  defp reviews(task), do: Enum.filter(rounds(task), &(&1.role == :review))

  defp await_verdict do
    assert_receive {:author, {:review_gate_verdict, verdict}}, Timing.scale(30_000)
    verdict
  end

  defp await_session(n) do
    assert_receive {:session, ^n, opts}, Timing.scale(30_000)
    opts
  end

  defp stop_gate(gate) do
    ref = Process.monitor(gate)
    GenServer.stop(gate, :normal)
    assert_receive {:DOWN, ^ref, :process, ^gate, _}, Timing.scale(5_000)
  end

  defp wait_until(fun, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + Timing.scale(10_000)

    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("condition not met within timeout")

      true ->
        Process.sleep(20)
        wait_until(fun, deadline)
    end
  end

  describe "passing checks" do
    test "run at the reviewed head before the reviewer, who is told the results", ctx do
      task = ticket(ctx)
      start_gate(ctx, task, [approve()], check_runner: runner([ran(0, "ok")]))

      assert_receive {:check, request}, Timing.scale(30_000)
      refute_received {:session, _, _}
      assert request.command == "test -f feature.txt"
      assert request.cwd == "."
      assert request.task_id == task.id
      assert request.repo == @repo
      assert request.placement == :host

      %{prompt: prompt} = Map.new(await_session(0))
      assert prompt =~ "ACCEPTANCE CHECKS"
      assert prompt =~ head(ctx)
      assert prompt =~ "test -f feature.txt"
      assert prompt =~ "give it its own CRITERIA line"
      # A ticket with only checks still gets the breakdown instruction.
      assert prompt =~ "CRITERIA:"

      assert {:approve, _} = await_verdict()

      assert [%{verdict: :approve, check_results: results}] = reviews(task)
      assert results["head_sha"] == head(ctx)

      assert [%{"id" => "c1", "status" => "pass", "history" => "pass (never observed failing)"}] =
               results["items"]
    end

    test "an APPROVE with no CRITERIA breakdown is not honored", ctx do
      task = ticket(ctx)
      bare = says(["VERDICT: APPROVE", "VERIFICATION: FULL", "arb done"])
      start_gate(ctx, task, [bare, approve()], check_runner: runner([ran(0)]))

      await_session(0)
      %{prompt: _} = Map.new(await_session(1))
      assert {:approve, _} = await_verdict()
    end

    test "a ticket without checks is reviewed as before", ctx do
      task = ticket(ctx, %{acceptance_checks: nil, acceptance: "- [ ] the feature works"})
      start_gate(ctx, task, [approve()], check_runner: runner([ran(1)]))

      %{prompt: prompt} = Map.new(await_session(0))
      refute prompt =~ "ACCEPTANCE CHECKS"
      assert {:approve, _} = await_verdict()
      refute_received {:check, _}
      assert [%{check_results: nil}] = reviews(task)
    end
  end

  describe "a failed check" do
    test "goes to the implementer and no reviewer is started", ctx do
      task = ticket(ctx)
      runner = runner([ran(1, "boom: feature is broken")])
      gate = start_gate(ctx, task, [[@revise_hang]], check_runner: runner)

      %{prompt: prompt} = Map.new(await_session(0))
      assert prompt =~ "You are an IMPLEMENTER worker"
      assert prompt =~ "test -f feature.txt"
      assert prompt =~ "cwd: `.`"
      assert prompt =~ "exit code: 1"
      assert prompt =~ "boom: feature is broken"
      refute prompt =~ "A reviewer (a ReviewGate) has reviewed the work"

      assert [row] = reviews(task)
      assert row.verdict == :request_changes
      assert row.round == 1
      assert row.finding_count == 1
      assert row.finding_ids == nil
      assert row.reviewer_model == nil
      assert [%{"status" => "fail", "exit_code" => 1}] = row.check_results["items"]
      assert :sys.get_state(gate).open_findings == []

      stop_gate(gate)
    end

    test "is fixed, run again at the new head, and shown as red to green", ctx do
      task = ticket(ctx)
      runner = runner([ran(1, "boom"), ran(0, "ok")])
      start_gate(ctx, task, [fix(), approve()], check_runner: runner)

      before = head(ctx)
      %{prompt: prompt} = Map.new(await_session(1))
      assert prompt =~ "failed in round 1, passes now"
      refute head(ctx) == before

      assert {:approve, _} = await_verdict()

      assert [first, second] = reviews(task)
      assert first.check_results["head_sha"] == before
      assert second.check_results["head_sha"] == head(ctx)
      assert second.round == 2
      assert [%{"history" => "failed in round 1, passes now"}] = second.check_results["items"]
    end

    test "at the last round ends the review as REQUEST_CHANGES", ctx do
      task = ticket(ctx)
      start_gate(ctx, task, [], check_runner: runner([ran(1, "boom")]), rounds: 1)

      assert {:request_changes, payload} = await_verdict()
      assert payload =~ "boom"
      refute_received {:session, _, _}
      assert [%{verdict: :request_changes}] = reviews(task)
    end

    test "left unfixed by a fix round that changes nothing parks, without a second try", ctx do
      task = ticket(ctx)
      idle = says(["I changed nothing", "arb done"])
      start_gate(ctx, task, [idle, approve()], check_runner: runner([ran(1, "boom")]), rounds: 3)

      assert {:parked, :commit_gate_no_changes, _} = await_verdict()
      await_session(0)
      refute_received {:session, 1, _}
      assert [%{role: :review}] = reviews(task)
    end

    test "blocks the reviewer's APPROVE when the reviewer is run anyway", ctx do
      configure(ctx, %{"short_circuit_failed_verify" => false})
      task = ticket(ctx)
      runner = runner([ran(1, "boom")])
      gate = start_gate(ctx, task, [approve(), [@revise_hang]], check_runner: runner)

      %{prompt: review} = Map.new(await_session(0))
      assert review =~ "FAILED"

      %{prompt: revise} = Map.new(await_session(1))
      assert revise =~ "You are an IMPLEMENTER worker"
      assert revise =~ "boom"
      assert revise =~ "test -f feature.txt"

      refute_received {:author, {:review_gate_verdict, _}}
      # The row is honest about what the reviewer said; the check is what blocks it.
      assert [%{verdict: :approve, converged: false} = row] = reviews(task)
      assert [%{"status" => "fail"}] = row.check_results["items"]
      stop_gate(gate)
    end

    test "is added to the findings of a reviewer's REQUEST_CHANGES", ctx do
      configure(ctx, %{"short_circuit_failed_verify" => false})
      task = ticket(ctx)

      reject =
        says([
          "VERDICT: REQUEST_CHANGES",
          "- **High**: the guard is missing (feature.txt:1). Suggested fix: add it.",
          "VERIFICATION: FULL",
          "arb done"
        ])

      gate =
        start_gate(ctx, task, [reject, [@revise_hang]], check_runner: runner([ran(1, "boom")]))

      await_session(0)
      %{prompt: revise} = Map.new(await_session(1))
      assert revise =~ "the guard is missing"
      assert revise =~ "boom"

      assert [%{verdict: :request_changes, finding_count: 1} = row] = reviews(task)
      assert [%{"status" => "fail"}] = row.check_results["items"]
      assert [%{id: "F1.1"}] = :sys.get_state(gate).open_findings
      stop_gate(gate)
    end

    test "still goes to the implementer when every unmet criterion is coordinator-only", ctx do
      configure(ctx, %{"short_circuit_failed_verify" => false})
      task = ticket(ctx)

      reject =
        says([
          "VERDICT: REQUEST_CHANGES",
          "CRITERIA:",
          "- [NOT MET] c1 — [NEEDS-COORDINATOR] needs a deploy to observe",
          "- **High**: the check cannot pass before a deploy (feature.txt:1). Suggested fix: none.",
          "VERIFICATION: FULL",
          "arb done"
        ])

      gate = start_gate(ctx, task, [reject, [@revise_hang]], check_runner: runner([ran(1)]))

      await_session(0)
      %{prompt: revise} = Map.new(await_session(1))
      assert revise =~ "You are an IMPLEMENTER worker"
      stop_gate(gate)
    end

    test "a reviewer that calls it a PARTIAL gap is not re-prompted for that", ctx do
      task = ticket(ctx)

      partial = rejects("VERIFICATION: PARTIAL — did not re-run `test -f feature.txt`")
      gate = start_gate(ctx, task, [partial], check_runner: runner([ran(0)]))

      await_session(0)
      %{prompt: prompt} = Map.new(await_session(1))
      assert prompt =~ "You are an IMPLEMENTER worker"
      stop_gate(gate)
    end

    test "a PARTIAL over a branch command that was not run is re-prompted", ctx do
      file = [%{"id" => "r1", "text" => "e2e passes", "verify" => %{"command" => "make e2e"}}]
      Archeto.Test.GitFixture.commit!(ctx.wt, %{"checks.json" => Jason.encode!(file)}, "checks")
      task = ticket(ctx, %{acceptance_checks_path: "checks.json"})

      partial = rejects("VERIFICATION: PARTIAL — did not run `make e2e`")
      gate = start_gate(ctx, task, [partial], check_runner: runner([ran(0)]))

      %{prompt: first} = Map.new(await_session(0))
      assert first =~ "new or changed on this branch"
      %{prompt: prompt} = Map.new(await_session(1))
      refute prompt =~ "You are an IMPLEMENTER worker"
      assert prompt =~ "VERIFICATION: PARTIAL"
      stop_gate(gate)
    end
  end

  # The real `OfflineCommand.Remote` claim, with a stand-in for the node's executor.
  describe "on a node with one free slot" do
    test "the checks run in the slot the reviewer was placed in", ctx do
      ctx.ws
      |> Ash.update!(%{
        config: %{
          "repo_paths" => ctx.ws.config["repo_paths"],
          "review" => %{"required" => true, "require_ci_green" => false},
          "worker" => %{"placement" => "prefer_remote"},
          "agent" => %{
            "security" => %{"repos" => %{@repo => %{"sandbox" => %{"backend" => "podman"}}}}
          }
        }
      })

      row = %{
        id: "node-one",
        name: "one",
        kind: :machine,
        state: :online,
        health: :ready,
        labels: [],
        workspace_ids: [],
        live: 0,
        max: 1,
        capacity: %{}
      }

      offline = Map.put(row, :caps, %{"image" => "registry", "offline_command" => true})
      test = self()
      image = "reg.example/w@sha256:" <> String.duplicate("a", 64)

      on_the_node = fn request, opts ->
        answer =
          Archeto.Worker.OfflineCommand.run(
            request,
            opts ++
              [
                executor: Archeto.Test.OfflineFakeExecutor,
                nodes: [offline],
                image: "localhost/x:1",
                publish: [stub: fn _ -> {:ok, %{ref: image}} end]
              ]
          )

        send(test, {:node_check, answer, Archeto.Test.OfflineFakeExecutor.reserved()})
        answer
      end

      task = ticket(ctx)

      start_gate(ctx, task, [approve()],
        check_runner: on_the_node,
        command: approve(),
        placement_opts: [nodes: [row], remote_available?: true]
      )

      assert_receive {:node_check, answer, reserved}, Timing.scale(30_000)
      assert {:ok, %{exit_status: 0}} = answer
      # One slot, the gate's own: the run claimed no second one.
      assert [%{node: "node-one"}] = Enum.filter(reserved, &(&1.node == "node-one"))
      assert Enum.any?(reserved, &(&1.task_id == task.id and &1.node == "node-one"))

      assert {:approve, _} = await_verdict()
    end
  end

  describe "a check that cannot be run" do
    test "is retried twice and then parks, with nobody started and no round used", ctx do
      task = ticket(ctx)
      gate = start_gate(ctx, task, [], check_runner: runner([{:unavailable, :no_sandbox}]))
      ref = Process.monitor(gate)

      assert {:parked, :instrument_unavailable, detail} = await_verdict()
      assert detail =~ "test -f feature.txt"
      assert detail =~ "no usable sandbox"
      assert_received {:author, {:report, :review_gate_rounds, 0}}
      assert_receive {:DOWN, ^ref, :process, ^gate, _}, Timing.scale(5_000)

      for _ <- 1..3, do: assert_received({:check, _})
      refute_received {:check, _}
      refute_received {:session, _, _}
      assert rounds(task) == []
    end

    test "parks the ticket itself when no author is resident", ctx do
      task = ticket(ctx)

      gate =
        start_gate(ctx, task, [],
          author: nil,
          check_runner: runner([{:unavailable, :no_sandbox}])
        )

      ref = Process.monitor(gate)
      assert_receive {:DOWN, ^ref, :process, ^gate, _}, Timing.scale(30_000)
      ticket = Ash.get!(Issue, task.id)
      assert ticket.attention_cause == :instrument_unavailable
      assert ticket.notes =~ "the acceptance checks could not be run"
      refute ticket.notes =~ "INCONCLUSIVE"
    end

    test "goes on to the reviewer when a retry runs it", ctx do
      task = ticket(ctx)
      runner = runner([{:unavailable, :no_sandbox}, ran(0)])
      start_gate(ctx, task, [approve()], check_runner: runner)

      assert {:approve, _} = await_verdict()
      assert [%{check_results: %{"items" => [%{"status" => "pass"}]}}] = reviews(task)
    end

    test "is not what waiting for a free node is", ctx do
      task = ticket(ctx)
      busy = {:unavailable, :no_node_capacity}
      runner = runner([busy, busy, busy, busy, ran(0)])
      start_gate(ctx, task, [approve()], check_runner: runner)

      assert {:approve, _} = await_verdict()
      assert [%{round: 1}] = reviews(task)
    end

    test "is not stalled out by its author while the checks run", ctx do
      task = ticket(ctx)
      test = self()

      hangs = fn _request, _opts ->
        send(test, {:checking, self()})
        Process.sleep(:infinity)
      end

      gate = start_gate(ctx, task, [], check_runner: hangs)
      assert_receive {:checking, _}, Timing.scale(30_000)

      {:ok, author} =
        Worker.start(
          task_id: task.id,
          repo: @repo,
          workspace_id: ctx.ws.id,
          meta: %{
            branch: ctx.branch,
            worktree_path: ctx.wt,
            target_branch: "main",
            merge_title: "Merge",
            review_required: true,
            review_spawn: false
          }
        )

      on_exit(fn -> Archeto.Test.ProcessCleanup.stop(author, :normal) end)
      :ok = Worker.advance(author, :claude)
      send(author, {:__claude_session_done__, "arb done"})

      :sys.replace_state(author, fn s ->
        meta =
          Map.merge(s.meta, %{
            review_gate_pid: gate,
            review_gate_ref: Process.monitor(gate),
            review_gate_liveness_ms: 50,
            review_gate_stall_ms: 200
          })

        %{s | meta: meta}
      end)

      ref = Process.monitor(gate)
      send(author, {:__review_gate_liveness__, gate})

      # Well past the stall limit: a check run has nothing in flight but itself.
      refute_receive {:DOWN, ^ref, :process, ^gate, _}, Timing.scale(1_000)
      assert %{waiting_on: :review_gate} = Worker.state(author)
      stop_gate(gate)
    end

    test "a check process that dies parks the same way", ctx do
      task = ticket(ctx)
      dies = fn _request, _opts -> Process.exit(self(), :kill) end
      start_gate(ctx, task, [], check_runner: dies)

      assert {:parked, :instrument_unavailable, _} = await_verdict()
      refute_received {:session, _, _}
    end
  end

  describe "review turned off after the checks were set" do
    test "the ticket that completes lists the checks that did not run", ctx do
      task = ticket(ctx)

      Ash.update!(ctx.ws, %{config: %{"repo_paths" => ctx.ws.config["repo_paths"]}})

      {:ok, run} =
        Worker.start(
          task_id: task.id,
          repo: @repo,
          workspace_id: ctx.ws.id,
          meta: %{
            branch: ctx.branch,
            repo_path: ctx.sandbox.repo,
            worktree_path: ctx.wt,
            target_branch: "main",
            merge_title: "Merge"
          }
        )

      on_exit(fn -> Archeto.Test.ProcessCleanup.stop(run, :normal) end)
      :ok = Worker.advance(run, :claude)
      send(run, {:__claude_session_done__, "arb done"})

      wait_until(fn ->
        to_string(Ash.get!(Issue, task.id).notes) =~ "Acceptance checks did not run"
      end)

      assert Ash.get!(Issue, task.id).notes =~ "c1: `test -f feature.txt`"
    end
  end

  # No `check_runner`: the gate's own request through `OfflineCommand`'s host
  # backend, with a stand-in `bwrap` that runs the command.
  describe "with the real offline runner" do
    @describetag :linux

    setup ctx do
      for key <- [:worker_jail_available, :worker_jail_bwrap] do
        previous = Application.fetch_env(:archeto, key)

        on_exit(fn ->
          case previous do
            {:ok, value} -> Application.put_env(:archeto, key, value)
            :error -> Application.delete_env(:archeto, key)
          end
        end)
      end

      bwrap = OfflineFakes.bwrap!(Path.join(ctx.sandbox.root, "fake-bin"))
      Application.put_env(:archeto, :worker_jail_available, true)
      Application.put_env(:archeto, :worker_jail_bwrap, bwrap)
      :ok
    end

    test "runs the command in the review checkout at the head", ctx do
      items = [
        %{
          "id" => "c1",
          "text" => "the checkout is at the head",
          "verify" => %{"command" => "git rev-parse HEAD && cat feature.txt"}
        }
      ]

      task = ticket(ctx, %{acceptance_checks: items})
      start_gate(ctx, task, [approve()], [])

      assert {:approve, _} = await_verdict()
      assert [%{check_results: %{"items" => [result]}}] = reviews(task)
      assert result["status"] == "pass"
      assert result["exit_code"] == 0
      assert result["output_excerpt"] =~ head(ctx)
      assert result["output_excerpt"] =~ "work"
    end
  end

  describe "a gate stopped while checks run" do
    test "takes the check process with it", ctx do
      task = ticket(ctx)
      test = self()

      hangs = fn _request, _opts ->
        send(test, {:checking, self()})
        Process.sleep(:infinity)
      end

      gate = start_gate(ctx, task, [], check_runner: hangs)
      assert_receive {:checking, pid}, Timing.scale(30_000)
      ref = Process.monitor(pid)

      assert %{phase: :running_checks} = GenServer.call(gate, :snapshot)

      # A restart here finds a held review pass on the ticket and runs the round again.
      assert %{"phase" => "reviewing", "held" => true, "round" => 1} =
               ReviewPass.stored(Ash.get!(Issue, task.id))

      stop_gate(gate)
      assert ReviewPass.stored(Ash.get!(Issue, task.id)) == nil
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, Timing.scale(5_000)
    end
  end
end
