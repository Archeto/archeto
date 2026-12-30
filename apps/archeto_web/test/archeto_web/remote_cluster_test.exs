defmodule ArchetoWeb.RemoteClusterTest do
  @moduledoc """
  K14 (bd-54nxyr, `docs/design/remote-workers.md` K§2.4, K§3.2): a Kubernetes cluster node
  end to end across the real halves. The primary is real: `NodeController`
  (`/nodes/enroll`, `/nodes/cluster`), `NodeSocket`/`NodeChannel` over a Bandit listener,
  the node's `Session`, `Executor.Node`. The agent is real too: `Archeto.NodeAgent.Supervisor`
  with `ARB_AGENT_BACKEND=k8s` boots `K8s.Boot`, which enrols with the operator's join
  token, starts the controller (`K8s.NodeTree`) and connects.

  The Kubernetes API server is `Archeto.Test.FakeK8sApi`. **Nothing here touches a real
  cluster** (no kubeconfig is read; the `:k8s`-tagged suite is the real-cluster one).
  """
  use ArchetoWeb.ChannelCase, async: false

  @moduletag :tmp_dir
  @moduletag :capture_log

  alias Archeto.NodeAgent.K8s.ConfigLoader
  alias Archeto.NodeAgent.K8s.Lease
  alias Archeto.Nodes
  alias Archeto.Nodes.{InstallId, Overview, RateLimit, Registry, Session}
  alias Archeto.Settings
  alias Archeto.Test.FakeK8sApi
  alias Archeto.Test.K8sPodFixtures, as: Fx
  alias Archeto.Worker.Executor.Node, as: Executor
  alias ArchetoWeb.NodeTestEndpoint

  # The primary's version, and the deployed release `NodeFixtures.install_release!/1` names.
  @version "9.9.9"
  @release "v9.9.9"
  @canary_image "#{Fx.registry()}/beam@sha256:#{Fx.digest()}"

  @all_closed """
  probe api closed
  probe controller_port closed
  probe foreign closed
  probe internet closed
  probe metadata closed
  probe node closed
  probe bridge open
  canary done
  """

  setup %{tmp_dir: tmp_dir} do
    data = Path.join(tmp_dir, "data")
    ArchetoWeb.NodeFixtures.use_data_home!(data)
    ArchetoWeb.NodeFixtures.install_release!(data)
    put_env_restoring(:archeto, :node_primary_version, @version)
    put_env_restoring(:archeto_web, :node_session_opts, tick_ms: :infinity)
    RateLimit.reset()
    on_exit(&RateLimit.reset/0)

    on_exit(fn ->
      for {pid, _} <- Registry.list(),
          do: Archeto.ProcessTeardown.stop_child(Archeto.Nodes.SessionSupervisor, pid)
    end)

    Phoenix.PubSub.subscribe(Archeto.PubSub, Nodes.topic())
    NodeTestEndpoint.configure()
    start_supervised!(NodeTestEndpoint)
    url = "http://127.0.0.1:#{NodeTestEndpoint.port()}"

    {:ok, _} = Settings.set_nodes_public_url(url)
    {:ok, _} = Settings.set_nodes_registry(Fx.registry())

    on_exit(fn ->
      Settings.set_nodes_public_url(nil)
      Settings.set_nodes_registry(nil)
    end)

    {:ok, %{token: join}} =
      Nodes.mint_join_token([kind: "cluster", name: "k3s-e2e"], "operator:test")

    home = Path.join(System.tmp_dir!(), "rc-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)
    on_exit(fn -> ArchetoWeb.TmpCleanup.rm_rf_settled(home) end)
    token_file = Path.join(home, "token")
    File.write!(token_file, join <> "\n")
    config_path = Path.join(home, "controller.yaml")
    File.write!(config_path, "max_concurrent: 2\n")

    cluster = cluster!()

    %{
      url: url,
      home: home,
      token_file: token_file,
      config_path: config_path,
      api: cluster.api,
      client: cluster.client
    }
  end

  defp put_env_restoring(app, key, value) do
    previous = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    on_exit(fn ->
      case previous do
        {:ok, v} -> Application.put_env(app, key, v)
        :error -> Application.delete_env(app, key)
      end
    end)
  end

  # What the install's manifests leave in the namespace (K9): the placeholders the
  # controller fills, its Service, Deployment and Lease, and a ResourceQuota.
  defp cluster! do
    cluster = FakeK8sApi.start!(namespace: "wardmast-workers")
    FakeK8sApi.enforce_psa(cluster.api)
    api = cluster.api
    FakeK8sApi.set_clock(api, DateTime.utc_now())

    for name <- ~w(wardmast-node-credential wardmast-controller-ca),
        do: FakeK8sApi.put_secret(api, %{"metadata" => %{"name" => name}, "type" => "Opaque"})

    FakeK8sApi.put_config_map(api, %{"metadata" => %{"name" => "wardmast-ca"}})

    FakeK8sApi.put_service(api, %{
      "metadata" => %{"name" => "wardmast-controller"},
      "spec" => %{"clusterIP" => "127.0.0.1"}
    })

    FakeK8sApi.put_deployment(api, %{
      "metadata" => %{
        "name" => "wardmast-controller",
        "uid" => "5f0c2a1e-1111-4222-8333-444455556666"
      },
      "spec" => %{
        "template" => %{
          "spec" => %{
            "containers" => [
              %{"name" => "controller", "image" => "#{Fx.registry()}/controller:1.0.0"}
            ]
          }
        }
      }
    })

    FakeK8sApi.put_lease(api, %{"metadata" => %{"name" => "wardmast-controller"}, "spec" => %{}})
    put_quota(api, %{})

    # The kubelet's part: a canary pod runs to completion with every probe closed but the
    # bridge; a worker pod stays as created (unscheduled) until a test moves it.
    FakeK8sApi.on_create(api, fn pod ->
      if get_in(pod, ["metadata", "labels", "wardmast.dev/canary"]),
        do:
          {Map.put(pod, "status", %{"phase" => "Succeeded"}),
           String.split(@all_closed, "\n", trim: true)},
        else: {pod, []}
    end)

    cluster
  end

  defp put_quota(api, used) do
    hard = %{"pods" => "8", "requests.cpu" => "16", "requests.memory" => "64Gi"}

    FakeK8sApi.put_quota(api, %{
      "metadata" => %{"name" => "wardmast-workers"},
      "spec" => %{"hard" => hard},
      "status" => %{"hard" => hard, "used" => used}
    })
  end

  # `opts`: `:version`, `:event_feed`, `:canary_from_primary`, `:env` (more of the pod's environment) and
  # `:controller` (more `Controller` options, such as its clock).
  defp boot_agent(ctx, opts \\ []) do
    readiness = [interval_ms: nil, poll_ms: 5, timeout_ms: 2_000]

    controller_supervisor =
      [listen_port: 0, targets: %{api: "10.43.0.1:443"}, readiness: readiness] ++
        if(opts[:canary_from_primary], do: [], else: [image: @canary_image]) ++
        controller_opts(opts[:controller])

    start_supervised!(
      {Archeto.NodeAgent.Supervisor,
       [
         env:
           Map.merge(
             %{
               "ARB_AGENT_BACKEND" => "k8s",
               "ARB_PRIMARY_URL" => ctx.url,
               "ARB_NODE_NAME" => "k3s-e2e",
               "ARB_K8S_SELF_UPGRADE" => "true",
               "KUBERNETES_SERVICE_HOST" => "10.43.0.1",
               "KUBERNETES_SERVICE_PORT" => "443",
               "HOSTNAME" => "wardmast-controller-6d9c7-x2b4q"
             },
             Keyword.get(opts, :env, %{})
           ),
         app_config: [],
         node_home: ctx.home,
         version: Keyword.get(opts, :version, @version),
         k8s_client: ctx.client,
         token_file: ctx.token_file,
         backoff: [base: 20, max: 80],
         tree: [
           event_feed: Keyword.get(opts, :event_feed, false),
           config_loader: [path: ctx.config_path, interval_ms: nil],
           informer: [backoff_ms: {5, 20}],
           pod_channel: [ip: {127, 0, 0, 1}, bridge_port: 0, boot_port: 0],
           controller_supervisor: controller_supervisor
         ]
       ]}
    )

    assert_receive {:node_state, node_id, :online}, ArchetoWeb.Test.Timing.scale(15_000)
    node_id
  end

  # `K8s.NodeTree` gives the controller these; a test's own options replace the list, so it
  # carries them too.
  defp controller_opts(nil), do: []

  defp controller_opts(extra),
    do: [
      controller: [lease: Lease, sink: Archeto.NodeAgent.Connection, event_feed: false] ++ extra
    ]

  defp wait_until(fun, tries \\ 300) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not met in time")
      true -> Process.sleep(20) && wait_until(fun, tries - 1)
    end
  end

  # The agent heartbeats every 10 s (the primary's fixed interval); a test that needs the
  # next one now sends the connection the timer message it would get.
  defp heartbeat_now, do: send(Archeto.NodeAgent.Connection, :heartbeat)

  defp spec(run, overrides \\ %{}) do
    Fx.wire_spec(
      Map.merge(
        %{
          "run" => run,
          "name" => "arb-#{run}",
          "install" => InstallId.get(),
          "image" => %{"tag" => "arbiter-dev/beam:abc", "ref" => @canary_image}
        },
        overrides
      )
    )
  end

  defp lease_held!, do: wait_until(fn -> Lease.held?(Lease) end)

  describe "boot and hello" do
    test "enrols over the real join flow, connects, and is listed as a cluster node", ctx do
      node_id = boot_agent(ctx)

      node = Nodes.get_node(node_id)
      assert node.kind == "cluster"
      assert node.name == "k3s-e2e"

      # The credential lives in the cluster's Secret, and it is the one the node uses.
      stored = FakeK8sApi.secret(ctx.api, "wardmast-node-credential")["data"]["credential"]
      assert "arbn_" <> _ = credential = Base.decode64!(stored)
      assert String.starts_with?(credential, "arbn_#{node_id}.")

      snapshot = Session.snapshot(node_id)
      assert snapshot.kind == "cluster"
      assert snapshot.k8s_version == "v1.31.2+fake"

      assert %{
               "backend" => "k8s",
               "image" => "registry",
               "limits" => "pod",
               "upgrade" => "image",
               "self_upgrade" => true,
               "namespace" => "wardmast-workers"
             } = snapshot.caps

      # The ConfigMap's max_concurrent is the node's ceiling, hence its effective cap.
      assert snapshot.capacity["ceiling"] == 2
      assert snapshot.max_workers == 2

      assert %{kind: :cluster} = Overview.get(node_id)
    end

    test "a restarted controller reads its Secret: same node, no second enrolment", ctx do
      node_id = boot_agent(ctx)
      stop_supervised!(Archeto.NodeAgent.Supervisor)
      # The join token is spent: only the stored credential can bring the node back.
      assert boot_agent(ctx) == node_id
      assert length(Nodes.list_nodes()) == 1
    end
  end

  describe "hb, capacity and the canary" do
    test "the canary's verdict reaches the primary, and so does a ConfigMap change", ctx do
      node_id = boot_agent(ctx)

      # Fail closed until the canary has proven the policies; then the controller pushes
      # the verdict and the node is placeable.
      wait_until(fn -> Session.snapshot(node_id).degraded == [] end)

      assert %{readiness: [%{"id" => "netpol", "status" => "ok"} | _]} =
               Session.snapshot(node_id)

      File.write!(ctx.config_path, "max_concurrent: 3\n")
      ConfigLoader.reload(ConfigLoader)

      assert_receive {:node_capacity, ^node_id, %{"ceiling" => 3}},
                     ArchetoWeb.Test.Timing.scale(5_000)

      assert Session.snapshot(node_id).max_workers == 3
    end

    test "with no image to run the canary on, the node stays degraded (fail closed)", ctx do
      node_id = boot_agent(ctx, canary_from_primary: true)

      # The primary has published neither a worker nor a controller image.
      wait_until(fn ->
        match?(
          %{readiness: [%{"id" => "netpol", "detail" => "not proven" <> _} | _]},
          Session.snapshot(node_id)
        )
      end)

      assert %{degraded: ["netpol_unenforced"], readiness: [netpol | _]} =
               Session.snapshot(node_id)

      assert netpol["detail"] =~ "not_published"
    end
  end

  describe "runs" do
    test "a pod is pending in hb, and the assign is answered once the worker runs", ctx do
      node_id = boot_agent(ctx)
      lease_held!()
      me = self()
      task = Task.async(fn -> Executor.prepare(%{id: node_id}, spec("run-e1"), owner: me) end)

      wait_until(fn -> FakeK8sApi.handle(ctx.api, {:get, "arb-run-e1"}) != nil end)
      heartbeat_now()
      wait_until(fn -> Session.run_stage(Registry.lookup(node_id), "run-e1") == :pending end)

      pod = FakeK8sApi.handle(ctx.api, {:get, "arb-run-e1"})

      FakeK8sApi.put_pod(
        ctx.api,
        Map.put(pod, "status", %{
          "phase" => "Running",
          "podIP" => "10.42.0.9",
          "conditions" => [%{"type" => "PodScheduled", "status" => "True"}],
          "containerStatuses" => [%{"name" => "worker", "state" => %{"running" => %{}}}]
        })
      )

      assert {:ok, %{run: "run-e1", node_id: ^node_id}} = Task.await(task, 15_000)
      assert Session.run_started?(Registry.lookup(node_id), "run-e1")
    end

    test "a spec the pod builder cannot represent is refused bad_spec", ctx do
      node_id = boot_agent(ctx)
      lease_held!()

      unpinned = %{"tag" => "x", "ref" => "docker.io/library/alpine:latest"}

      assert {:error, {:refused, "bad_spec", detail}} =
               Executor.prepare(%{id: node_id}, spec("run-e2", %{"image" => unpinned}),
                 owner: self()
               )

      assert detail =~ "image"
    end

    test "an image under no configured registry prefix is refused image_unavailable (KH13)",
         ctx do
      node_id = boot_agent(ctx)
      lease_held!()

      outside = %{
        "tag" => "x",
        "ref" => "docker.io/library/alpine@sha256:#{Fx.digest()}"
      }

      assert {:error, {:refused, "image_unavailable", detail}} =
               Executor.prepare(%{id: node_id}, spec("run-e2", %{"image" => outside}),
                 owner: self()
               )

      assert detail =~ "docker.io"
    end

    test "no ResourceQuota headroom is refused no_capacity: a hold, not a failure", ctx do
      node_id = boot_agent(ctx)
      lease_held!()
      put_quota(ctx.api, %{"pods" => "8"})

      assert {:error, {:refused, "no_capacity", detail}} =
               Executor.prepare(%{id: node_id}, spec("run-e3"), owner: self())

      assert detail =~ "ResourceQuota"
      assert FakeK8sApi.handle(ctx.api, {:get, "arb-run-e3"}) == nil
    end
  end

  # K15: a cluster run's output, its exit, and a controller restart, against the real
  # primary session and the real pod channel (the fake API server is the kubelet).
  describe "run completeness (K15)" do
    @pod_ip "10.42.0.9"

    defp pod_status(ctx, name, worker, snapshotter) do
      pod = FakeK8sApi.handle(ctx.api, {:get, name})

      FakeK8sApi.put_pod(
        ctx.api,
        Map.put(pod, "status", %{
          "phase" => if(worker == :running, do: "Running", else: "Succeeded"),
          "podIP" => @pod_ip,
          "conditions" => [%{"type" => "PodScheduled", "status" => "True"}],
          "containerStatuses" => [
            %{
              "name" => "worker",
              "state" =>
                if(worker == :running,
                  do: %{"running" => %{}},
                  else: %{"terminated" => %{"exitCode" => 0, "reason" => "Completed"}}
                )
            }
          ],
          "initContainerStatuses" => [
            %{"name" => "seed", "state" => %{"terminated" => %{"exitCode" => 0}}},
            %{
              "name" => "snapshotter",
              "state" =>
                if(snapshotter == :running,
                  do: %{"running" => %{}},
                  else: %{"terminated" => %{"exitCode" => 0, "reason" => "Completed"}}
                )
            }
          ]
        })
      )
    end

    defp place!(ctx, node_id, run, overrides \\ %{}) do
      me = self()

      task =
        Task.async(fn -> Executor.prepare(%{id: node_id}, spec(run, overrides), owner: me) end)

      name = "arb-" <> run
      wait_until(fn -> FakeK8sApi.handle(ctx.api, {:get, name}) != nil end)
      pod_status(ctx, name, :running, :running)
      assert {:ok, %{handle: handle}} = Task.await(task, 15_000)
      handle
    end

    test "the worker's log reaches its owner, and the exit waits for the final checkpoint",
         ctx do
      node_id = boot_agent(ctx)
      lease_held!()
      handle = place!(ctx, node_id, "run-s1")

      FakeK8sApi.push_log(ctx.api, "arb-run-s1", "hello from the pod")

      assert_receive {^handle, {:data, {:eol, "hello from the pod"}}},
                     ArchetoWeb.Test.Timing.scale(10_000)

      FakeK8sApi.push_log(ctx.api, "arb-run-s1", "second line")

      assert_receive {^handle, {:data, {:eol, "second line"}}},
                     ArchetoWeb.Test.Timing.scale(10_000)

      # the worker ends; the snapshotter is still forwarding the final checkpoint
      FakeK8sApi.push_log(ctx.api, "arb-run-s1", "the last line")
      pod_status(ctx, "arb-run-s1", :exited, :running)
      refute_receive {^handle, {:outcome, _}}, 400

      pod_status(ctx, "arb-run-s1", :exited, :complete)

      assert_receive {^handle, {:data, {:eol, "the last line"}}},
                     ArchetoWeb.Test.Timing.scale(10_000)

      assert_receive {^handle, {:outcome, %{exit_code: 0, oom?: false}}},
                     ArchetoWeb.Test.Timing.scale(10_000)

      assert_receive {^handle, {:exit_status, 0}}, ArchetoWeb.Test.Timing.scale(10_000)

      # the primary has the exit: the controller lets the clean pod go
      wait_until(fn -> FakeK8sApi.handle(ctx.api, {:get, "arb-run-s1"}) == nil end)
    end

    test "a run with no output still ends", ctx do
      node_id = boot_agent(ctx)
      lease_held!()
      handle = place!(ctx, node_id, "run-s2")
      pod_status(ctx, "arb-run-s2", :exited, :complete)
      assert_receive {^handle, {:outcome, %{exit_code: 0}}}, ArchetoWeb.Test.Timing.scale(10_000)
    end

    test "after a controller restart the adopted pod's bridges work again and its output resumes",
         ctx do
      alias Archeto.NodeAgent.PodChannel.Runs

      node_id = boot_agent(ctx)
      lease_held!()

      bridges = [%{"name" => "proxy", "path" => "/var/lib/arb/run/sockets/proxy.sock"}]
      handle = place!(ctx, node_id, "run-s3", %{"bridges" => bridges})
      ip = {10, 42, 0, 9}

      # what `/boot` gave the pod: its leaves, read back out of the tar
      pod = FakeK8sApi.handle(ctx.api, {:get, "arb-run-s3"})
      nonce = pod_env(pod, "ARB_BOOT_NONCE")
      wait_until(fn -> match?({:ok, _, _}, peek_redeem(nonce, ip)) end)
      {:ok, files} = :erl_tar.extract({:binary, redeemed_tar!()}, [:memory])
      files = Map.new(files, fn {n, b} -> {to_string(n), b} end)
      [{:Certificate, proxy, _}] = :public_key.pem_decode(files["tls/proxy.crt"])
      [{:Certificate, control, _}] = :public_key.pem_decode(files["tls/control.crt"])

      assert {:ok, %{run: "run-s3", name: "proxy"}} = Runs.authorize(Runs, :bridge, proxy, ip)

      FakeK8sApi.push_log(ctx.api, "arb-run-s3", "before the restart")

      assert_receive {^handle, {:data, {:eol, "before the restart"}}},
                     ArchetoWeb.Test.Timing.scale(10_000)

      # the controller restarts: every process of the tree, the pod channel's run table with it
      old = Process.whereis(Runs)
      Process.exit(Process.whereis(Archeto.NodeAgent.PodChannel), :kill)
      wait_until(fn -> (pid = Process.whereis(Runs)) != nil and pid != old end)
      wait_until(fn -> "run-s3" in live_runs() end)

      # the same leaves, from the same pod, are let in as before; nothing else is
      assert {:ok, %{run: "run-s3", name: "proxy"}} = Runs.authorize(Runs, :bridge, proxy, ip)
      assert {:ok, %{run: "run-s3"}} = Runs.authorize(Runs, :control, control, ip)
      assert {:error, :wrong_ip} = Runs.authorize(Runs, :bridge, proxy, {10, 42, 0, 99})
      assert :ok = Archeto.NodeAgent.PodChannel.push_command("run-s3", %{"op" => "checkpoint"})

      # and the output carries on after what the owner already has, with no replay
      wait_until(fn -> Session.run_started?(Registry.lookup(node_id), "run-s3") end)
      FakeK8sApi.push_log(ctx.api, "arb-run-s3", "after the restart")

      assert_receive {^handle, {:data, {:eol, "after the restart"}}},
                     ArchetoWeb.Test.Timing.scale(15_000)

      refute_received {^handle, {:data, {:eol, "before the restart"}}}
      refute_received {^handle, {:outcome, _}}
    end

    defp pod_env(pod, name) do
      pod["spec"]["initContainers"]
      |> Enum.flat_map(&(&1["env"] || []))
      |> Enum.find_value(fn
        %{"name" => ^name, "value" => value} -> value
        _ -> nil
      end)
    end

    # `Runs.redeem/3` spends the nonce, so the tar is kept from the first success.
    defp peek_redeem(nonce, ip) do
      result =
        Archeto.NodeAgent.PodChannel.Runs.redeem(Archeto.NodeAgent.PodChannel.Runs, nonce, ip)

      with {:ok, _run, tar} <- result, do: Process.put(:redeemed_tar, tar)
      result
    end

    defp redeemed_tar!, do: Process.get(:redeemed_tar)

    defp live_runs do
      Archeto.NodeAgent.PodChannel.Runs.live_runs(Archeto.NodeAgent.PodChannel.Runs)
    catch
      :exit, _ -> []
    end
  end

  # bd-z516ip: a worker printed a 1.3 MB stdout line, the controller sent it in one frame,
  # and the node socket closed with 1009, over and over, taking every run on the node with
  # it. The primary's socket here has the production frame limit (1 MiB).
  describe "a stdout line over the node socket's frame limit" do
    test "arrives whole and once, and the other run keeps its output and bridge", ctx do
      node_id = boot_agent(ctx)
      lease_held!()
      proxy = echo_listener!()
      long = place!(ctx, node_id, "run-long")

      other =
        place!(ctx, node_id, "run-other", %{
          "bridges" => [%{"name" => "proxy", "path" => proxy}]
        })

      client = agent_client()
      pod_sock = open_bridge!("run-other", "proxy")
      echo!(pod_sock, "before the long line")

      line = long_line()
      FakeK8sApi.push_log(ctx.api, "arb-run-long", line)
      FakeK8sApi.push_log(ctx.api, "arb-run-other", "from the other run")
      echo!(pod_sock, "during the long line")

      assert_same!(receive_line(long), line)

      assert_receive {^other, {:data, {:eol, "from the other run"}}},
                     ArchetoWeb.Test.Timing.scale(10_000)

      FakeK8sApi.push_log(ctx.api, "arb-run-long", "the next line")

      assert_receive {^long, {:data, {:eol, "the next line"}}},
                     ArchetoWeb.Test.Timing.scale(10_000)

      echo!(pod_sock, "after the long line")
      # the socket that was up before the line is the one that is up after it
      assert agent_client() == client
      refute_received {^long, {:data, _}}
    end

    test "a disconnect in the middle of it loses and repeats no byte", ctx do
      node_id = boot_agent(ctx)
      lease_held!()
      handle = place!(ctx, node_id, "run-cut")
      session = Registry.lookup(node_id)
      client = agent_client()
      line = long_line()

      # the primary stops taking frames: the node sends its window and stops mid-line
      :ok = :sys.suspend(session)
      FakeK8sApi.push_log(ctx.api, "arb-run-cut", line)

      wait_until(fn ->
        {:message_queue_len, n} = Process.info(session, :message_queue_len)
        n >= 16
      end)

      ArchetoWeb.NodeSocket.disconnect(node_id)
      wait_until(fn -> agent_client() != client end)
      :ok = :sys.resume(session)

      assert_same!(receive_line(handle), line)

      FakeK8sApi.push_log(ctx.api, "arb-run-cut", "the next line")

      assert_receive {^handle, {:data, {:eol, "the next line"}}},
                     ArchetoWeb.Test.Timing.scale(15_000)

      refute_received {^handle, {:data, _}}
    end

    test "from the event feed arrives whole and once", ctx do
      alias Archeto.NodeAgent.K8s.{Controller, LogFollower}

      node_id = boot_agent(ctx, event_feed: true)
      lease_held!()
      handle = place!(ctx, node_id, "run-ev")
      client = agent_client()
      wait_until(fn -> match?({:ok, _}, Controller.event_feed("run-ev")) end)
      {:ok, follower} = Controller.event_feed("run-ev")

      line = long_line()
      bytes = line <> "\nthe next line\n"
      chunk = 64 * 1024

      shipper =
        Task.async(fn ->
          for at <- 0..(byte_size(bytes) - 1)//chunk do
            part = binary_part(bytes, at, min(chunk, byte_size(bytes) - at))
            {:ok, _} = LogFollower.push_events(follower, at, part, false)
          end
        end)

      assert_same!(receive_line(handle), line)

      assert_receive {^handle, {:data, {:eol, "the next line"}}},
                     ArchetoWeb.Test.Timing.scale(10_000)

      Task.await(shipper, ArchetoWeb.Test.Timing.scale(30_000))
      assert agent_client() == client
    end

    # 3 MiB, distinct all the way through, so a lost, repeated or reordered piece shows.
    defp long_line do
      1..600_000
      |> Enum.map_join(",", &Integer.to_string/1)
      |> binary_part(0, 3 * 1024 * 1024)
    end

    # One whole line, from the `{:noeol, chunk}` messages the primary cuts it into.
    defp receive_line(handle, acc \\ []) do
      receive do
        {^handle, {:data, {:noeol, part}}} -> receive_line(handle, [acc, part])
        {^handle, {:data, {:eol, rest}}} -> IO.iodata_to_binary([acc, rest])
      after
        ArchetoWeb.Test.Timing.scale(20_000) ->
          flunk("no whole line: #{IO.iodata_length(acc)} bytes of it arrived")
      end
    end

    # `==` on megabytes would have ExUnit diff them on a failure.
    defp assert_same!(got, want) do
      assert got == want,
             "got #{byte_size(got)} bytes, want #{byte_size(want)}; " <>
               "they agree on the first #{:binary.longest_common_prefix([got, want])}"
    end

    defp agent_client, do: :sys.get_state(Archeto.NodeAgent.Connection).client

    # The primary's own end of a run's bridge (its egress proxy socket): an echo.
    defp echo_listener! do
      dir = Path.join(System.tmp_dir!(), "e#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      path = Path.join(dir, "p.sock")

      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, packet: :raw, active: false, ifaddr: {:local, path}])

      start_supervised!({Task, fn -> echo_accept(listener) end})
      path
    end

    defp echo_accept(listener) do
      with {:ok, sock} <- :gen_tcp.accept(listener) do
        echo_loop(sock)
        echo_accept(listener)
      end
    end

    defp echo_loop(sock) do
      with {:ok, bytes} <- :gen_tcp.recv(sock, 0),
           :ok <- :gen_tcp.send(sock, bytes),
           do: echo_loop(sock)
    end

    # What the pod's bridge client holds: its connection is handed to the agent's bridge,
    # as the pod channel's `:9443` listener does once it has authorized it.
    defp open_bridge!(run, name) do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listener)
      {:ok, pod} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      {:ok, agent} = :gen_tcp.accept(listener)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(agent, Process.whereis(Archeto.NodeAgent.Bridge))
      :ok = Archeto.NodeAgent.Bridge.adopt(run, name, agent, :tcp)
      pod
    end

    defp echo!(pod, text) do
      :ok = :gen_tcp.send(pod, text)

      assert {:ok, ^text} =
               :gen_tcp.recv(pod, byte_size(text), ArchetoWeb.Test.Timing.scale(10_000))
    end
  end

  # bd-671hxe (K8S-17, `docs/design/remote-workers.md` §10.4 for a cluster): the controller
  # advertises `run_hold`/`run_adopt`, so a primary restart shorter than the agent's
  # `restart_grace` leaves a live run's pod running, held, for a new Worker to adopt. A run
  # the node cannot hand over (fenced, past its wall budget) is collected instead, once.
  describe "adoption across a primary restart" do
    alias Archeto.NodeAgent.K8s.Controller
    alias Archeto.Nodes.{Adoption, Recovery}
    alias Archeto.Worker
    alias Archeto.Worker.ClaudeSession
    alias Archeto.Workers.Run

    # The Worker's row: the run is placed under its id, as a real spawn places it.
    defp run_row!(node_id) do
      Ash.create!(Run, %{
        task_id: "bd-k17-#{System.unique_integer([:positive])}",
        base_task_id: "bd-k17",
        repo: "trib/repo",
        kind: :implement,
        provider: "claude",
        state: :working,
        node_id: node_id,
        started_at: DateTime.utc_now()
      })
    end

    # A placed run whose owner (this process) has taken `line` and left the run to the node,
    # as a Worker does when the primary stops: not cancelled, its pod left running.
    defp left_to_node!(ctx, node_id, line) do
      run = run_row!(node_id)
      handle = place!(ctx, node_id, run.id)

      FakeK8sApi.push_log(ctx.api, "arb-" <> run.id, line)
      assert_receive {^handle, {:data, {:eol, ^line}}}, ArchetoWeb.Test.Timing.scale(10_000)
      # the controller has the primary's cursor for it before the primary goes
      wait_until(fn -> Map.has_key?(:sys.get_state(Controller).acked, run.id) end)

      :ok = Executor.abandon(handle)
      run
    end

    # The primary restarting: every session is gone with its run table, and the new BEAM
    # draws a new boot_epoch.
    defp restart_primary! do
      old = Nodes.boot_epoch()

      for {pid, _} <- Registry.list(),
          do: Archeto.ProcessTeardown.stop_child(Archeto.Nodes.SessionSupervisor, pid)

      :persistent_term.erase({Nodes, :boot_epoch})
      refute Nodes.boot_epoch() == old
    end

    # `Dispatch.adopt/2`'s spawn, minus the ticket: the adopting Worker's own
    # `ClaudeSession.start/1` with `adopt:`, its primary half (egress, image plan, published
    # CLI) stood in for as for a placement, the node as `Overview` lists it.
    defp spawn_adopt(ctx, node_id) do
      for key <- [:worker_container_available, :worker_container_network_available],
          do: put_env_restoring(:archeto, key, true)

      worktree = worktree!(ctx)

      fn %Run{} = run, opts ->
        info = Adoption.adopt_info(run)
        {:ok, w} = Worker.start(task_id: run.task_id, repo: "arbiter", meta: %{adopt: info})
        adopt = Map.put(info, :timeout_ms, Keyword.get(opts, :adopt_timeout_ms))

        session_opts =
          [owner: w, adopt: adopt] ++ remote_session_opts(ctx, worktree, run.task_id, node_id)

        case ClaudeSession.start(session_opts) do
          {:ok, {:remote, _}} ->
            _ = Worker.advance(w, :claude)
            {:ok, %{worker_pid: w}}

          {:error, reason} ->
            :ok = Worker.abandon_adoption(w)
            {:error, reason}
        end
      end
    end

    # The ticket's private clone the run was placed from (the markers `PrivateClone` reads).
    defp worktree!(ctx) do
      repo = Path.join(ctx.home, "primary-home")
      File.mkdir_p!(Path.join(repo, "lib"))
      git!(repo, ["init", "-q", "-b", "main"])
      git!(repo, ["config", "user.email", "t@example.com"])
      git!(repo, ["config", "user.name", "t"])
      File.write!(Path.join(repo, "lib/a.txt"), "a\n")
      git!(repo, ["add", "-A"])
      git!(repo, ["commit", "-q", "-m", "base"])
      git!(repo, ["checkout", "-q", "-b", "arbiter/e2e"])
      git!(repo, ["config", "arbiter.mainRepo", repo])
      git!(repo, ["config", "arbiter.branch", "arbiter/e2e"])
      repo
    end

    defp git!(dir, args) do
      {out, 0} =
        System.cmd("git", args,
          cd: dir,
          env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_SYSTEM", "/dev/null"}],
          stderr_to_stdout: true
        )

      out
    end

    defp remote_session_opts(ctx, worktree, task_id, node_id) do
      alias Archeto.Agents.SecurityPolicy

      sockets = Path.join(ctx.home, "sockets")
      File.mkdir_p!(sockets)
      proxy = Path.join(sockets, "proxy.sock")
      bridge = Path.join(sockets, "arb.sock")
      File.write!(proxy, "")
      File.write!(bridge, "")

      egress = fn _opts ->
        {:ok, [proxy_socket: proxy, proxy_port: 38_001, bridges: [{38_002, bridge}]], "rtest"}
      end

      [
        worktree_path: worktree,
        command: ["sh", "-c", ~s(exec "$@" < /dev/null), "sh", "/opt/arbiter/cli/claude"],
        env: [{"CLAUDE_CODE_OAUTH_TOKEN", "tok"}, {"ARB_WORKER_BEAD_ID", task_id}],
        security:
          SecurityPolicy.merge(SecurityPolicy.base(), %{"sandbox" => %{"backend" => "podman"}}),
        provider: "claude",
        image: "localhost/arbiter-dev/beam:abc123",
        publish: [stub: fn _ -> {:ok, %{ref: @canary_image}} end],
        egress: egress,
        arb_token: "arb-tok",
        node: Overview.get(node_id)
      ]
    end

    defp recover!(ctx, adopt_fun) do
      run_ctx = %{home: ctx.home, branch: "arbiter/e2e", base: "main", seeded_paths: []}

      Recovery.await(
        primary?: true,
        node_timeout_ms: 20_000,
        total_timeout_ms: 30_000,
        cluster_settle_ms: 20_000,
        adopt_fun: adopt_fun,
        context_fun: fn %Run{} -> {:ok, run_ctx} end
      )
    end

    defp pod_uid(ctx, run),
      do: FakeK8sApi.handle(ctx.api, {:get, "arb-" <> run.id})["metadata"]["uid"]

    defp deletes_of(ctx, run) do
      path = "/pods/arb-" <> run.id

      ctx.api
      |> FakeK8sApi.requests()
      |> Enum.filter(&(&1.method == "DELETE" and String.ends_with?(&1.path, path)))
    end

    defp rows_for(task_id) do
      require Ash.Query
      Run |> Ash.Query.filter(task_id == ^task_id) |> Ash.read!() |> Enum.map(& &1.id)
    end

    defp never_adopt, do: fn _run, _opts -> flunk("no Worker is started for this run") end

    test "a new Worker adopts the run: the same pod and row, nothing quiesced, output carries on",
         ctx do
      node_id = boot_agent(ctx)
      lease_held!()
      run = left_to_node!(ctx, node_id, "line-1")
      uid = pod_uid(ctx, run)
      adopt_fun = spawn_adopt(ctx, node_id)

      restart_primary!()
      Phoenix.PubSub.subscribe(Archeto.PubSub, "worker:" <> run.task_id)

      assert {:ok, report} = recover!(ctx, adopt_fun)
      assert report == %{run.id => :adopted}

      # a new Worker owns the run's row; the pod is the one placed before the restart, and
      # nothing deleted or quiesced it
      run_id = run.id
      adopter = Worker.whereis(run.task_id)
      assert is_pid(adopter)
      assert %{run_id: ^run_id, state: :working} = Worker.state(adopter)
      assert rows_for(run.task_id) == [run.id]
      assert %{state: :working, outcome: nil} = Ash.get!(Run, run.id)
      assert pod_uid(ctx, run) == uid
      assert deletes_of(ctx, run) == []

      # the pod prints after the adoption: it reaches the new Worker, and the line the old
      # owner had already taken is not delivered again
      FakeK8sApi.push_log(ctx.api, "arb-" <> run.id, "line-2")
      task_id = run.task_id

      assert_receive {:worker_output, ^task_id, "line-2"}, ArchetoWeb.Test.Timing.scale(10_000)
      refute_received {:worker_output, ^task_id, "line-1"}

      :ok = Worker.stop(adopter, :normal)
    end

    test "a run the agent fenced while the primary was away is collected, not adopted", ctx do
      node_id = boot_agent(ctx)
      lease_held!()
      run = left_to_node!(ctx, node_id, "line-1")

      # no primary at all for longer than restart_grace: the agent fences the run, which keeps
      # its pod for the collect (bd-zeyh6x)
      port = NodeTestEndpoint.port()
      stop_supervised!(NodeTestEndpoint)
      restart_primary!()
      wait_until(fn -> :sys.get_state(Archeto.NodeAgent.Connection).phase != :ready end)
      send(Archeto.NodeAgent.Connection, :restart_grace_fence)

      wait_until(fn ->
        Enum.any?(Controller.report(Controller).runs, &(&1["run"] == run.id and &1["fenced"]))
      end)

      assert deletes_of(ctx, run) == []
      NodeTestEndpoint.configure(port: port)
      start_supervised!(NodeTestEndpoint)

      assert {:ok, report} = recover!(ctx, never_adopt())
      assert report == %{run.id => :collected}

      # quiesced with its grace period, so the snapshotter could take the final checkpoint
      assert [delete] = deletes_of(ctx, run)
      assert Jason.decode!(delete.body)["gracePeriodSeconds"] == 120
      assert Worker.whereis(run.task_id) == nil
      assert rows_for(run.task_id) == [run.id]
    end

    test "a run past its wall budget is refused by the node, and collected once", ctx do
      # the controller's clock, which the test moves on past the pods' wall budget
      skew = start_supervised!({Agent, fn -> 0 end}, id: :skew)
      clock = fn -> DateTime.add(DateTime.utc_now(), Agent.get(skew, & &1), :second) end

      node_id =
        boot_agent(ctx, env: %{"ARB_K8S_MAX_WALL_S" => "600"}, controller: [now_fun: clock])

      lease_held!()
      run = left_to_node!(ctx, node_id, "line-1")
      spawn = spawn_adopt(ctx, node_id)
      restart_primary!()
      Agent.update(skew, fn _ -> 600 end)

      test = self()

      adopt = fn r, opts ->
        send(test, :adopt_called)
        spawn.(r, opts)
      end

      assert {:ok, report} = recover!(ctx, adopt)
      assert report == %{run.id => :collected}

      # the Worker was started and asked; the node said no (`deadline`), so it gave the run
      # back and the run was collected, its pod deleted with its grace period
      assert_received :adopt_called
      assert Worker.whereis(run.task_id) == nil
      assert [delete] = deletes_of(ctx, run)
      assert Jason.decode!(delete.body)["gracePeriodSeconds"] == 120
      assert rows_for(run.task_id) == [run.id]
    end
  end

  describe "self-upgrade" do
    test "an outdated cluster node patches its own Deployment to this primary's image", ctx do
      node_id = boot_agent(ctx, version: "1.0.0")

      assert Session.snapshot(node_id).health == :outdated
      image = "#{Fx.registry()}/controller:#{@release}"

      wait_until(fn ->
        containers =
          FakeK8sApi.deployment(ctx.api, "wardmast-controller")["spec"]["template"]["spec"][
            "containers"
          ]

        match?([%{"name" => "controller", "image" => ^image}], containers)
      end)

      # It reports that it can patch itself, so no `kubectl set image` is shown for it.
      assert %{upgrade_command: nil, self_upgrade?: true} = Overview.get(node_id)
    end
  end
end
