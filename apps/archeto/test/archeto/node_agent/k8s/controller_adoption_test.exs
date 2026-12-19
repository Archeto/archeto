defmodule Archeto.NodeAgent.K8s.ControllerAdoptionTest do
  # bd-671hxe (`docs/design/remote-workers.md` §10.4.3, for a cluster): a run the primary holds
  # across its restart, and the new Worker that adopts it, on the controller core against the
  # fake API server and the real informer. A held run keeps its pod (the same uid), unattached;
  # `adopt/2` attaches it again and its output carries on after the primary's last cursor. A
  # run that cannot be continued is refused, and left as it is for the quiesce that follows.
  use ExUnit.Case, async: true

  alias Archeto.NodeAgent.K8s.Client
  alias Archeto.NodeAgent.K8s.ConfigLoader
  alias Archeto.NodeAgent.K8s.Controller
  alias Archeto.NodeAgent.K8s.Informer
  alias Archeto.Nodes.StdoutFrame
  alias Archeto.Test.FakeK8sApi
  alias Archeto.Test.FakePodChannel
  alias Archeto.Test.K8sPodFixtures

  @moduletag :tmp_dir

  @t0 ~U[2026-10-10 12:00:00Z]
  @labels %{"wardmast.dev/install" => "inst-1", "wardmast.dev/node" => "node-1"}
  @scheduled %{"type" => "PodScheduled", "status" => "True"}
  # the pod's wall budget (`identity.max_wall_s`)
  @max_wall_s 3600

  setup %{tmp_dir: dir} do
    env = FakeK8sApi.start!(namespace: "arb")
    config_path = Path.join(dir, "controller.yaml")

    File.write!(config_path, """
    max_concurrent: 4
    timeouts: {schedule_s: 30, grace_s: 120, retain_failed_s: 300, fence_hold_s: 600}
    """)

    loader =
      start_supervised!(
        {ConfigLoader, path: config_path, interval_ms: nil, notify: nil},
        id: :loader
      )

    channel = start_supervised!(FakePodChannel)
    clock = start_supervised!({Agent, fn -> @t0 end}, id: :clock)
    {:ok, Map.merge(env, %{loader: loader, channel: channel, clock: clock})}
  end

  # -- harness -------------------------------------------------------------------

  defp start_informer(env, id) do
    informer =
      start_supervised!(
        {Informer,
         client: env.client,
         label_selector: Client.label_selector(@labels),
         backoff_ms: {5, 20},
         name: nil},
        id: id
      )

    :ok = Informer.await_sync(informer, 5_000)
    informer
  end

  defp start_controller(env, n \\ 1) do
    informer = start_informer(env, {:informer, n})
    clock = env.clock

    controller =
      start_supervised!(
        {Controller,
         client: env.client,
         informer: informer,
         config_loader: env.loader,
         lease: nil,
         pod_channel: {FakePodChannel, env.channel},
         identity: %{
           registry: K8sPodFixtures.registry(),
           install_id: "inst-1",
           node_id: "node-1",
           owner_uid: "0b6c1d7e-8f35-4a58-9c1f-3d2f1b1c1a11",
           bridge_addr: "10.43.98.199",
           gate_addr: "10.43.0.1:443",
           own_pod: "wardmast-controller-7d9f-abc",
           max_wall_s: @max_wall_s
         },
         sink: self(),
         observer: self(),
         now_fun: fn -> Agent.get(clock, & &1) end,
         tick_ms: nil,
         event_feed: false,
         name: nil},
        id: {:controller, n}
      )

    _ = Controller.run_ids(controller)
    controller
  end

  defp stop_controller(n) do
    stop_supervised!({:controller, n})
    stop_supervised!({:informer, n})
  end

  defp advance(env, seconds), do: Agent.update(env.clock, &DateTime.add(&1, seconds, :second))

  defp wire(n) do
    id = "run-" <> Base.encode16(<<n::64>>, case: :lower)

    K8sPodFixtures.wire_spec(%{
      "run" => id,
      "name" => "arb-run-" <> binary_part(Base.encode16(<<n::64>>, case: :lower), 4, 12),
      "image" => %{
        "tag" => "arbiter-dev/beam:abc",
        "ref" => "#{K8sPodFixtures.registry()}/beam@sha256:#{K8sPodFixtures.digest()}"
      }
    })
  end

  defp run_id(n), do: wire(n)["run"]
  defp pod_name(n), do: wire(n)["name"]

  defp assign!(controller, n) do
    assert {:ok, run} = Controller.assign(controller, wire(n))
    run
  end

  defp set_status(env, n, status) do
    pod = FakeK8sApi.handle(env.api, {:get, pod_name(n)})
    updated = FakeK8sApi.put_pod(env.api, Map.put(pod, "status", status))
    Process.put({:rv, run_id(n)}, updated["metadata"]["resourceVersion"])
    updated
  end

  defp observed(run, tag) do
    rv = Process.get({:rv, run})
    assert_receive {:run_observed, ^run, ^tag, ^rv}, 5_000
  end

  defp starting_status do
    %{
      "phase" => "Pending",
      "startTime" => "2026-10-10T12:00:05Z",
      "conditions" => [@scheduled],
      "initContainerStatuses" => [%{"name" => "seed", "state" => %{"running" => %{}}}]
    }
  end

  defp running_status do
    %{
      "phase" => "Running",
      "startTime" => "2026-10-10T12:00:05Z",
      "podIP" => "10.42.0.17",
      "conditions" => [@scheduled],
      "containerStatuses" => [
        %{"name" => "worker", "state" => %{"running" => %{"startedAt" => "2026-10-10T12:00:20Z"}}}
      ],
      "initContainerStatuses" => [
        %{"name" => "seed", "state" => %{"terminated" => %{"exitCode" => 0}}},
        %{"name" => "snapshotter", "state" => %{"running" => %{}}}
      ]
    }
  end

  # The worker is done; the snapshotter is `:running` (taking the final snapshot) or has
  # `:complete`d.
  defp exited_status(snapshotter) do
    snap =
      case snapshotter do
        :running -> %{"running" => %{}}
        :complete -> %{"terminated" => %{"exitCode" => 0, "reason" => "Completed"}}
      end

    %{
      "phase" => "Succeeded",
      "startTime" => "2026-10-10T12:00:05Z",
      "podIP" => "10.42.0.17",
      "conditions" => [@scheduled],
      "containerStatuses" => [
        %{
          "name" => "worker",
          "state" => %{"terminated" => %{"exitCode" => 0, "reason" => "Completed"}}
        }
      ],
      "initContainerStatuses" => [
        %{"name" => "seed", "state" => %{"terminated" => %{"exitCode" => 0}}},
        %{"name" => "snapshotter", "state" => snap}
      ]
    }
  end

  defp running!(env, controller, n) do
    run = assign!(controller, n)
    set_status(env, n, running_status())
    observed(run, :running)
    assert_receive {:run_push, ^run, "run.ready", _}, 5_000
    run
  end

  defp frame!(run) do
    assert_receive {:run_push, ^run, "stdout", {:binary, frame}}, 5_000
    assert {:ok, ^run, {:cursor, cursor}, bytes} = StdoutFrame.decode(frame)
    {cursor, bytes}
  end

  defp pod_uid(env, n), do: FakeK8sApi.handle(env.api, {:get, pod_name(n)})["metadata"]["uid"]

  defp deletes(env),
    do: Enum.filter(FakeK8sApi.requests(env.api), &(&1.method == "DELETE"))

  defp delete_body(request), do: Jason.decode!(request.body)

  defp runs_by_state(controller) do
    controller
    |> Controller.report()
    |> Map.fetch!(:runs)
    |> Map.new(&{&1["run"], &1["state"]})
  end

  # What a restarted primary's `hello_ok` does to a run it answers `hold`: it holds no cursor
  # for it (its run table is new), and its `attach_all` leaves the run out.
  defp hold!(controller, runs) do
    :ok = Controller.resume(controller, %{})
    :ok = Controller.attach_all(controller, runs)
  end

  # -- hold and adopt ------------------------------------------------------------------

  describe "a run the primary holds across its restart" do
    test "keeps its pod, unattached; adopt attaches it and its output carries on after the primary's cursor",
         env do
      controller = start_controller(env)
      run = running!(env, controller, 1)
      uid = pod_uid(env, 1)

      FakeK8sApi.push_log(env.api, pod_name(1), "one")
      {c1, "one\n"} = frame!(run)
      FakeK8sApi.push_log(env.api, pod_name(1), "two")
      {c2, "two\n"} = frame!(run)
      # the old primary took "one"; it went down before it acknowledged "two"
      Controller.ack(controller, run, c1)

      # held: not announced, not deleted, through the primary's whole hold
      hold!(controller, [run])
      refute_receive {:run_push, ^run, _, _}, 100
      advance(env, 150)
      :ok = Controller.tick(controller)
      assert deletes(env) == []
      assert %{^run => "running"} = runs_by_state(controller)

      # a new Worker takes it over: the same pod, its output resent from the primary's cursor
      assert :ok = Controller.adopt(controller, run)
      pod = pod_name(1)

      assert_receive {:run_push, ^run, "run.ready",
                      %{"run" => ^run, "container" => ^pod, "adopted" => true}},
                     5_000

      assert {^c2, "two\n"} = frame!(run)
      refute_receive {:run_push, ^run, "stdout", _}, 100

      FakeK8sApi.push_log(env.api, pod_name(1), "three")
      assert {_c3, "three\n"} = frame!(run)

      assert deletes(env) == []
      assert pod_uid(env, 1) == uid
      assert %{^run => "running"} = runs_by_state(controller)
    end

    test "a run that never wrote a line is adopted, and its first line reaches the new owner",
         env do
      controller = start_controller(env)
      run = running!(env, controller, 1)
      hold!(controller, [run])

      assert :ok = Controller.adopt(controller, run)
      assert_receive {:run_push, ^run, "run.ready", %{"adopted" => true}}, 5_000
      refute_receive {:run_push, ^run, "stdout", _}, 100

      FakeK8sApi.push_log(env.api, pod_name(1), "first")
      assert {_c, "first\n"} = frame!(run)
    end

    test "adopting a run the table does not hold is :not_found", env do
      controller = start_controller(env)
      assert {:error, :not_found} = Controller.adopt(controller, "run-nope")
    end

    test "hold expired: nobody took it over, so the primary's quiesce deletes it with its grace",
         env do
      FakeK8sApi.graceful_deletes(env.api)
      controller = start_controller(env)
      run = running!(env, controller, 1)
      hold!(controller, [run])

      # the primary's hold (`hold_ms`) ran out with no Worker asking for the run: `quiesce`
      assert :ok = Controller.cancel(controller, run, "quiesced", collect: true)
      assert [delete] = deletes(env)
      assert delete_body(delete)["gracePeriodSeconds"] == 120
      assert {:error, {:refused, "quiescing"}} = Controller.adopt(controller, run)

      # the snapshotter's SIGTERM upload done, the pod goes: its exit is the primary's collect
      FakeK8sApi.delete_pod(env.api, pod_name(1))
      assert_receive {:run_push, ^run, "exit", _}, 5_000
      refute_receive {:run_push, ^run, "run.ready", %{"adopted" => true}}, 100
    end
  end

  # -- refusals ----------------------------------------------------------------------

  describe "a run that cannot be continued is refused and left as it is" do
    test "fenced: the primary was away longer than restart_grace; the quiesce that follows collects it",
         env do
      controller = start_controller(env)
      run = running!(env, controller, 1)

      # the node agent's no-socket fence (restart_grace) ran while the primary was away
      :ok = Controller.fence(controller, run)
      hold!(controller, [run])

      assert {:error, {:refused, "fenced"}} = Controller.adopt(controller, run)
      refute_receive {:run_push, ^run, "run.ready", _}, 100
      assert deletes(env) == []

      # the primary collects it instead: deleted with its grace period, for the final snapshot
      assert :ok = Controller.cancel(controller, run, "quiesced", collect: true)
      assert [delete] = deletes(env)
      assert delete_body(delete)["gracePeriodSeconds"] == 120
    end

    test "past its wall budget (max_wall_s): the pod's deadline is near, so it is collected",
         env do
      controller = start_controller(env)
      run = running!(env, controller, 1)
      hold!(controller, [run])

      advance(env, @max_wall_s)
      assert {:error, {:refused, "deadline"}} = Controller.adopt(controller, run)
      assert deletes(env) == []
    end

    test "inside its wall budget it is still adopted", env do
      controller = start_controller(env)
      run = running!(env, controller, 1)
      hold!(controller, [run])

      advance(env, @max_wall_s - 1)
      assert :ok = Controller.adopt(controller, run)
    end

    test "a worker that has not started yet, or whose exit is being held, is refused", env do
      controller = start_controller(env)
      pending = assign!(controller, 1)

      starting = assign!(controller, 2)
      set_status(env, 2, starting_status())
      observed(starting, :starting)

      # the worker ended; the snapshotter is still forwarding the final checkpoint
      ending = running!(env, controller, 3)
      set_status(env, 3, exited_status(:running))
      observed(ending, :exit)

      hold!(controller, [pending, starting, ending])

      assert {:error, {:refused, "pending"}} = Controller.adopt(controller, pending)
      assert {:error, {:refused, "starting"}} = Controller.adopt(controller, starting)
      assert {:error, {:refused, "terminating"}} = Controller.adopt(controller, ending)
      refute_receive {:run_push, _, "run.ready", %{"adopted" => true}}, 100
      assert deletes(env) == []
    end

    test "a run that exited is refused", env do
      controller = start_controller(env)
      run = running!(env, controller, 1)
      set_status(env, 1, exited_status(:complete))
      observed(run, :exit)
      assert_receive {:run_push, ^run, "exit", _}, 5_000
      hold!(controller, [run])

      assert {:error, {:refused, "exited"}} = Controller.adopt(controller, run)
    end

    test "a run being cancelled or quiesced is refused", env do
      FakeK8sApi.graceful_deletes(env.api)
      controller = start_controller(env)
      cancelled = running!(env, controller, 1)
      quiesced = running!(env, controller, 2)
      hold!(controller, [cancelled, quiesced])

      assert :ok = Controller.cancel(controller, cancelled, "stop")
      assert :ok = Controller.cancel(controller, quiesced, "quiesced", collect: true)

      assert {:error, {:refused, "cancelling"}} = Controller.adopt(controller, cancelled)
      assert {:error, {:refused, "quiescing"}} = Controller.adopt(controller, quiesced)
      refute_receive {:run_push, _, "run.ready", %{"adopted" => true}}, 100
    end
  end

  # -- the stream's position after a controller restart ------------------------------------

  describe "a controller restarted under the held run" do
    test "with no word from any primary on the stream's position, the run is refused", env do
      first = start_controller(env, 1)
      run = running!(env, first, 1)
      FakeK8sApi.push_log(env.api, pod_name(1), "one")
      {_c1, "one\n"} = frame!(run)
      stop_controller(1)

      # the primary restarted too: nobody can say how much of the output it already has, and
      # reading from the start would replay it to the new Worker
      second = start_controller(env, 2)
      observed(run, :running)
      hold!(second, [run])

      assert {:error, {:refused, "no_cursor"}} = Controller.adopt(second, run)
      refute_receive {:run_push, ^run, "run.ready", %{"adopted" => true}}, 100
    end

    test "with the cursor a primary gave it since, the run is adopted with no replay", env do
      first = start_controller(env, 1)
      run = running!(env, first, 1)
      FakeK8sApi.push_log(env.api, pod_name(1), "one")
      {c1, "one\n"} = frame!(run)
      stop_controller(1)

      # the controller restarts while the primary is up: its hello_ok says where it stands
      second = start_controller(env, 2)
      observed(run, :running)
      :ok = Controller.resume(second, %{run => c1})
      :ok = Controller.attach_all(second, [])
      assert_receive {:run_push, ^run, "run.ready", _}, 5_000

      # later the primary restarts and holds the run
      hold!(second, [run])
      assert :ok = Controller.adopt(second, run)
      assert_receive {:run_push, ^run, "run.ready", %{"adopted" => true}}, 5_000
      refute_receive {:run_push, ^run, "stdout", _}, 150

      FakeK8sApi.push_log(env.api, pod_name(1), "two")
      assert {_c2, "two\n"} = frame!(run)
    end
  end
end
