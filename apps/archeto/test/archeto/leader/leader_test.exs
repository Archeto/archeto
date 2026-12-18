defmodule Archeto.LeaderTest do
  # K8S-13 (bd-2qfxlc): the single-writer fence. Real lease rows, real
  # supervisors, short TTLs; every wait is a message or a monitor, never a sleep.
  use Archeto.DataCase, async: false

  alias Archeto.Leader
  alias Archeto.Leader.Lease

  @ttl 5_000
  @tick 25

  setup do
    :ok = Lease.ensure_table!()
    {:ok, lease: "leader-test-#{System.unique_integer([:positive])}"}
  end

  @doc false
  # A leader-only child: on start it reports what the lease row said at that
  # instant, so a test can see the lease was already held.
  def start_recorder(test_pid, tag, lease) do
    send(test_pid, {:child_started, tag, Lease.current(lease)})
    Agent.start_link(fn -> tag end)
  end

  defp recorder(test, tag, lease) do
    %{id: tag, start: {__MODULE__, :start_recorder, [test, tag, lease]}}
  end

  defp start_instance(name, lease, children, extra \\ []) do
    opts =
      [
        name: name,
        lease: lease,
        holder: Atom.to_string(name),
        ttl_ms: @ttl,
        renew_ms: @tick,
        retry_ms: @tick,
        children: children,
        notify: self()
      ] ++ extra

    start_supervised!(Supervisor.child_spec({Leader.Supervisor, opts}, id: name))
  end

  test "the lease is held before any leader-only child starts, and in that order", %{lease: lease} do
    start_instance(:leader_order, lease, [recorder(self(), :sweep, lease)])

    assert_receive {:leader, :leader_order, :acquired, 1}
    assert_receive {:child_started, :sweep, %{holder: "leader_order", token: 1}}
    assert_receive {:leader, :leader_order, :children_started}

    assert Leader.leader?(:leader_order)
    assert Leader.fencing_token(:leader_order) == 1
    assert :ok = Leader.readiness(:leader_order)
  end

  defmodule SweepReconciler do
    @moduledoc false
    for step <- [
          :sweep_worker_process_groups,
          :reconcile_orphaned_runs,
          :reconcile_shutdown_casualties,
          :sweep_worker_scopes,
          :reconcile_ci_waits,
          :reconcile_review_passes,
          :reconcile_held_resumes,
          :reconcile_open_pr_tasks,
          :reconcile_resumable_tasks
        ] do
      def unquote(step)(_opts) do
        send(Application.fetch_env!(:archeto, :leader_test_pid), {:sweep_step, unquote(step)})
        {:ok, 0}
      end
    end

    def restarted_ids(_), do: []
  end

  @doc false
  # The real boot sweep, run as a leader-only child with its recovery and
  # reconciler stubbed to report the lease row they ran under.
  def start_sweep(test_pid, name, lease) do
    Application.put_env(:archeto, :leader_test_pid, test_pid)

    recovery = fn _opts ->
      send(test_pid, {:recovery, Lease.current(lease)})
      {:ok, :skipped}
    end

    Archeto.Boot.ReconcileSweep.steps(
      primary?: Leader.leader?(name),
      reconciler: SweepReconciler,
      recovery: recovery
    )

    Agent.start_link(fn -> :swept end)
  end

  test "boot recovery and the reconcile sweep run only after the lease is acquired", %{
    lease: lease
  } do
    on_exit(fn -> Application.delete_env(:archeto, :leader_test_pid) end)
    sweep = %{id: :sweep, start: {__MODULE__, :start_sweep, [self(), :leader_sweep, lease]}}
    start_instance(:leader_sweep, lease, [sweep])

    assert_receive {:leader, :leader_sweep, :children_started}

    # Messages are causally ordered (the lease notice is sent before the
    # children's starter is spawned), so the mailbox is the order things ran in.
    tags =
      self()
      |> Process.info(:messages)
      |> elem(1)
      |> Enum.map(fn
        {:leader, _, event, _token} -> event
        {:leader, _, event} -> event
        {:recovery, %{holder: "leader_sweep", token: 1}} -> :recovery_under_lease
        {:sweep_step, step} -> step
      end)

    assert tags == [
             :acquired,
             :recovery_under_lease,
             :sweep_worker_process_groups,
             :reconcile_orphaned_runs,
             :reconcile_shutdown_casualties,
             :sweep_worker_scopes,
             :reconcile_ci_waits,
             :reconcile_review_passes,
             :reconcile_held_resumes,
             :reconcile_open_pr_tasks,
             :reconcile_resumable_tasks
           ]
  end

  test "a second instance cannot acquire while the first holds, and stays not ready",
       %{lease: lease} do
    start_instance(:leader_one, lease, [recorder(self(), :one, lease)])
    assert_receive {:child_started, :one, _}

    start_instance(:leader_two, lease, [recorder(self(), :two, lease)])
    # Several retry rounds against a held lease, each refused.
    for _ <- 1..3, do: assert_receive({:leader, :leader_two, :held}, 2_000)

    refute_received {:child_started, :two, _}
    refute Leader.leader?(:leader_two)
    assert {:error, :not_leader} = Leader.readiness(:leader_two)
    assert Leader.leader?(:leader_one)
  end

  test "a standby takes over after expiry; the old leader stops its children", %{lease: lease} do
    start_instance(:leader_old, lease, [recorder(self(), :old, lease)])
    assert_receive {:child_started, :old, _}
    child = Process.whereis(Leader.children_supervisor(:leader_old))
    old_child = child |> DynamicSupervisor.which_children() |> hd() |> elem(1)
    ref = Process.monitor(old_child)

    start_instance(:leader_new, lease, [recorder(self(), :new, lease)])

    # The old leader stalls (a NotReady node): it cannot renew, the lease expires.
    old = Leader.whereis(:leader_old)
    :ok = :sys.suspend(old)
    :ok = Lease.expire!(lease)

    assert_receive {:leader, :leader_new, :acquired, 2}, 5_000
    assert_receive {:child_started, :new, %{holder: "leader_new", token: 2}}
    assert Leader.leader?(:leader_new)

    # It wakes up, finds the lease is gone and stops everything it was running.
    :ok = :sys.resume(old)
    assert_receive {:leader, :leader_old, :lost}, 5_000
    assert_receive {:DOWN, ^ref, :process, ^old_child, _}, 5_000
    refute Leader.leader?(:leader_old)
    assert {:error, :not_leader} = Leader.readiness(:leader_old)
  end

  test "a leader that stepped down becomes a candidate again and restarts its children",
       %{lease: lease} do
    start_instance(:leader_again, lease, [recorder(self(), :again, lease)])
    assert_receive {:leader, :leader_again, :acquired, 1}
    assert_receive {:leader, :leader_again, :children_started}

    # Someone else's takeover and release, then ours: a fresh token, children restarted.
    :ok = Lease.expire!(lease)
    {:ok, 2} = Lease.acquire(lease, "interloper", 60_000)
    assert_receive {:leader, :leader_again, :lost}, 5_000
    assert_receive {:leader, :leader_again, :children_stopped}, 5_000

    :ok = Lease.release(lease, "interloper", 2)
    assert_receive {:leader, :leader_again, :acquired, 3}, 5_000
    assert_receive {:child_started, :again, %{token: 3}}, 5_000
  end

  test "stopping the instance frees the lease for the next one at once", %{lease: lease} do
    start_instance(:leader_stop, lease, [recorder(self(), :stop, lease)])
    assert_receive {:child_started, :stop, %{token: 1}}

    :ok = stop_supervised(:leader_stop)

    refute Lease.valid?(lease, "leader_stop", 1)
    assert {:ok, 2} = Lease.acquire(lease, "next", 60_000)
  end

  test "leader?/1 is false when no Leader runs" do
    refute Leader.leader?(:leader_nobody)
    assert Leader.fencing_token(:leader_nobody) == nil
    assert :ok = Leader.readiness(:leader_nobody)
  end

  test "a leader child that fails to start fails the boot loudly and frees the lease",
       %{lease: lease} do
    Process.flag(:trap_exit, true)
    bad = %{id: :bad, start: {Kernel, :exit, [:boom]}}
    sup = start_supervised!(Leader.children_spec(:leader_bad))
    assert is_pid(sup)

    {:ok, pid} =
      Leader.start_link(
        name: :leader_bad,
        lease: lease,
        holder: "bad",
        ttl_ms: @ttl,
        renew_ms: @tick,
        retry_ms: @tick,
        children: [bad]
      )

    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, {:leader_boot_failed, _}}, 5_000
    refute Lease.valid?(lease, "bad", 1)
  end
end
