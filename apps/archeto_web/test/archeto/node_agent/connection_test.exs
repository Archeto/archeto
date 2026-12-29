defmodule Archeto.NodeAgent.ConnectionTest do
  @moduledoc """
  The agent tree end to end against a real Phoenix endpoint under Bandit
  (docs/design/remote-workers.md §4.2, §6): connect, `hello` with version and
  readiness, heartbeats, reconnect with backoff, self-fence, and self-upgrade
  through the atomic `current` symlink. The server half is a test stand-in
  (`ArchetoWeb.FakeNode`); the real one is RW6.
  """
  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias Archeto.NodeAgent.Config
  alias Archeto.NodeAgent.Connection
  alias Archeto.NodeAgent.Status
  alias Archeto.NodeAgent.Upgrader
  alias ArchetoWeb.FakeNode

  @credential "arbn_node123." <> String.duplicate("A", 52)

  @readiness %{
    ready: true,
    installed: true,
    checks: [%{id: "podman", name: "podman", status: "ok", detail: "podman 5.8.7", hint: nil}]
  }

  setup do
    home = Path.join(System.tmp_dir!(), "arb-conn-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(home, "releases/1.0.0/bin"))
    File.write!(Path.join(home, "releases/1.0.0/bin/archeto"), "old")
    File.ln_s!("releases/1.0.0", Path.join(home, "current"))
    on_exit(fn -> ArchetoWeb.TmpCleanup.rm_rf_settled(home) end)

    Application.put_env(:archeto_web, :fake_node_token, @credential)
    Application.put_env(:archeto_web, :fake_node_test_pid, self())

    Application.put_env(:archeto_web, :fake_node_hello_ok, %{
      "hb_interval" => 0.03,
      "fence_after" => 60
    })

    on_exit(fn ->
      for key <-
            ~w(fake_node_token fake_node_test_pid fake_node_hello_ok fake_node_style fake_node_ack? fake_node_tarball)a,
          do: Application.delete_env(:archeto_web, key)
    end)

    start_supervised!({Phoenix.PubSub, name: ArchetoWeb.FakeNode.PubSub})
    start_supervised!(FakeNode.endpoint_spec())

    %{home: home, port: FakeNode.port()}
  end

  # Starts the agent's own tree pieces under the test supervisor, with unique
  # names so a failed test cannot leak a registered process into the next.
  defp start_agent(ctx, overrides \\ []) do
    test_pid = self()

    {:ok, config} =
      Config.load(
        [
          env: %{},
          primary_url: "http://127.0.0.1:#{ctx.port}",
          node_home: ctx.home,
          read_credential: fn _ -> {:ok, @credential} end,
          version: "1.0.0",
          hb_interval_ms: 30,
          fence_after_ms: 5_000,
          idle_poll_ms: 5,
          backoff: [base: 20, max: 80],
          readiness_fun: fn ->
            send(test_pid, :readiness_probed)
            @readiness
          end,
          halt_fun: fn -> send(test_pid, :halted) end
        ] ++ overrides
      )

    start_supervised!({Task.Supervisor, name: Archeto.NodeAgent.TaskSupervisor})
    start_supervised!({Status, path: config.status_path})
    start_supervised!({Upgrader, config: config})
    conn = start_supervised!({Connection, config: config})
    {conn, config}
  end

  defp status(config), do: config.status_path |> File.read!() |> Jason.decode!()

  test "connects with the credential and sends hello with version, proto and readiness", ctx do
    start_agent(ctx)

    assert_receive {:fake_node, :socket,
                    {:connect, %{"proto" => "1", "agent_version" => "1.0.0"}}},
                   5_000

    assert_receive {:fake_node, :joined, "node:node123"}, ArchetoWeb.Test.Timing.scale(5_000)
    assert_receive {:fake_node, :hello, hello}, ArchetoWeb.Test.Timing.scale(5_000)

    assert hello["agent_version"] == "1.0.0"
    assert hello["proto"] == 1
    assert hello["kind"] == "machine"
    assert hello["inventory"] == %{"runs" => [], "retained" => []}
    assert hello["caps"]["backend"] == "podman"
    assert is_binary(hello["arch"])
    assert hello["capacity"]["cpus"] >= 1

    assert hello["readiness"] == %{
             "ready" => true,
             "installed" => true,
             "checks" => [
               %{
                 "id" => "podman",
                 "name" => "podman",
                 "status" => "ok",
                 "detail" => "podman 5.8.7",
                 "hint" => nil
               }
             ]
           }
  end

  test "heartbeats at the interval hello_ok asks for, and records readiness in the status file",
       ctx do
    {_conn, config} = start_agent(ctx)

    assert_receive {:fake_node, :hb, %{"seq" => 1, "runs" => []}},
                   ArchetoWeb.Test.Timing.scale(5_000)

    assert_receive {:fake_node, :hb, %{"seq" => 2}}, ArchetoWeb.Test.Timing.scale(5_000)
    assert_receive {:fake_node, :hb, %{"seq" => 3}}, ArchetoWeb.Test.Timing.scale(5_000)

    st = status(config)
    assert st["state"] == "ready"
    assert st["agent_version"] == "1.0.0"
    assert st["node_id"] == "node123"
    assert st["readiness_ready"] == true
    refute inspect(st) =~ "AAAA"
  end

  test "hello_ok and hb_ack delivered as server pushes work too", ctx do
    Application.put_env(:archeto_web, :fake_node_style, :push)
    {_conn, config} = start_agent(ctx)

    assert_receive {:fake_node, :hb, %{"seq" => 2}}, ArchetoWeb.Test.Timing.scale(5_000)
    wait_until(fn -> status(config)["last_hb_ack_at"] != nil end)
    assert status(config)["state"] == "ready"
  end

  test "reconnects with backoff after the server drops the socket, and says hello again", ctx do
    {conn, _config} = start_agent(ctx)
    assert_receive {:fake_node, :hello, _}, ArchetoWeb.Test.Timing.scale(5_000)
    assert_receive {:fake_node, :hb, _}, ArchetoWeb.Test.Timing.scale(5_000)

    flush_fake_node()
    FakeNode.Endpoint.broadcast("node_socket:fake", "disconnect", %{})

    assert_receive {:fake_node, :hello, _}, ArchetoWeb.Test.Timing.scale(5_000)
    assert_receive {:fake_node, :hb, _}, ArchetoWeb.Test.Timing.scale(5_000)
    assert Connection.info(conn).phase == :ready
    # readiness is cached across reconnects: the (container-starting) probe ran once
    assert_received :readiness_probed
    refute_received :readiness_probed
  end

  test "keeps retrying while the primary is down, with a growing attempt count, then recovers",
       ctx do
    {conn, config} = start_agent(ctx)
    assert_receive {:fake_node, :hello, _}, ArchetoWeb.Test.Timing.scale(5_000)

    stop_supervised!(FakeNode.Endpoint)

    wait_until(fn -> status(config)["attempt"] >= 3 end)
    assert status(config)["state"] == "backoff"

    assert status(config)["last_error"] =~ "closed" or
             status(config)["last_error"] =~ "connect failed"

    refute Connection.info(conn).phase == :ready

    start_supervised!(FakeNode.endpoint_spec(port: ctx.port))
    assert_receive {:fake_node, :hello, _}, ArchetoWeb.Test.Timing.scale(5_000)
    wait_until(fn -> Connection.info(conn).phase == :ready end)
    # attempt resets on hello_ok
    assert Connection.info(conn).attempt == 0
  end

  test "a primary that refuses the credential is retried, never crashes the agent", ctx do
    Application.put_env(:archeto_web, :fake_node_token, "arbn_node123.rotated")
    {conn, config} = start_agent(ctx)

    wait_until(fn -> (status(config)["attempt"] || 0) >= 2 end)
    assert Process.alive?(conn)
    refute_received {:fake_node, :hello, _}
  end

  test "self-fences and reconnects when the primary stops acknowledging heartbeats", ctx do
    Application.put_env(:archeto_web, :fake_node_ack?, false)
    {_conn, config} = start_agent(ctx, fence_after_ms: 120)
    # the server grants only what hello_ok says; the test's hello_ok must not override it
    Application.put_env(:archeto_web, :fake_node_hello_ok, %{
      "hb_interval" => 0.03,
      "fence_after" => 0.12
    })

    assert_receive {:fake_node, :hello, _}, ArchetoWeb.Test.Timing.scale(5_000)
    assert_receive {:fake_node, :hb, _}, ArchetoWeb.Test.Timing.scale(5_000)

    wait_until(fn -> status(config)["fenced_at"] != nil end)
    # and it came back for another hello rather than sitting fenced
    assert_receive {:fake_node, :hello, _}, ArchetoWeb.Test.Timing.scale(5_000)
  end

  # RW12 (§10.4): what the agent quiesced is on disk, so it outlives the agent and is listed
  # in every hello until the primary has pulled it.
  test "hello lists what the agent retained", ctx do
    dir = Path.join([ctx.home, "runs", "kept", "retained"])
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "manifest.json"),
      Jason.encode!(%{
        "run" => "kept",
        "task" => "bd-1",
        "checkout" => %{"bytes" => 9},
        "transcripts" => nil,
        "retained_at" => "2026-10-07T00:00:00Z",
        "pulled" => false,
        "branch" => "never-sent"
      })
    )

    start_agent(ctx)
    assert_receive {:fake_node, :hello, hello}, ArchetoWeb.Test.Timing.scale(5_000)

    assert [%{"run" => "kept", "task" => "bd-1", "checkout" => %{"bytes" => 9}} = report] =
             hello["inventory"]["retained"]

    # a report, not a manifest: nothing the primary would have to trust for a path
    refute Map.has_key?(report, "branch")
  end

  # RW12 (§10.1): the agent self-fences at `fence_after`: it stops its containers, and the
  # run directory (shadow clone, transcripts) stays on the node.
  test "the self-fence stops a running container and keeps the run's directory", ctx do
    alias Archeto.NodeAgent.Runs

    stub = Path.join(ctx.home, "stub")
    podman = ArchetoWeb.StubPodman.install(stub)
    ArchetoWeb.StubPodman.write_mode(stub, "hang")
    rt = Path.join(ctx.home, "rt")
    File.mkdir_p!(rt)
    cli = Path.join(ctx.home, "claude")
    File.write!(cli, "#!/bin/sh\n")
    File.chmod!(cli, 0o755)

    for spec <- Runs.child_specs(), do: start_supervised!(spec)
    Application.put_env(:archeto_web, :fake_node_ack?, false)

    {_conn, config} =
      start_agent(ctx,
        fence_after_ms: 150,
        live_runs_fun: &Runs.inventory/0,
        run_opts: [
          podman: podman,
          runtime_dir: rt,
          require_tmpfs: false,
          image_fun: fn _image, _opts -> :ok end,
          files_fun: fn _sha, _name -> {:ok, cli} end,
          delegated_fun: fn -> ["memory", "pids", "cpu"] end
        ]
      )

    Application.put_env(:archeto_web, :fake_node_hello_ok, %{
      "hb_interval" => 0.03,
      "fence_after" => 0.15
    })

    spec = %{
      "version" => 1,
      "run" => "f1",
      "name" => "arb-f1",
      "image" => %{
        "tag" => "localhost/arbiter-dev/beam:abc123",
        "ref" => "reg.example/r/worker@sha256:" <> String.duplicate("a", 64)
      },
      "cwd" => "/work/tree",
      "mounts" => [
        %{"kind" => "worktree", "path" => "/work/tree"},
        %{"kind" => "home", "path" => "/work/home"},
        %{"kind" => "config_dir", "path" => "/work/config"},
        %{"kind" => "tmp", "path" => "/work/tmp"}
      ],
      "env" => %{},
      "secrets" => %{},
      "limits" => %{"memory" => "1g"},
      "command" => ["claude", "--print"]
    }

    opts = [config: config, sink: self(), node_id: config.node_id] ++ config.run_opts
    assert {:ok, "f1"} = Runs.assign(spec, opts)
    assert_receive {:run_push, "f1", "run.ready", _}, ArchetoWeb.Test.Timing.scale(5_000)

    wait_until(fn -> status(config)["fenced_at"] != nil end)

    # the container was removed by name, the run reported cancelled "fenced"
    assert_receive {:run_push, "f1", "exit", %{"cancelled" => true, "reason" => "fenced"}},
                   ArchetoWeb.Test.Timing.scale(5_000)

    assert stub_calls(stub) =~ "rm --force --ignore --time 0 arb-f1"
    assert File.dir?(Path.join([config.node_home, "runs", "f1", "worktree"]))
  end

  # bd-4p1vui (docs/design/remote-workers.md §10.4.8, §10.4.9): what the agent does across
  # a primary restart so a new Worker can adopt its runs.
  describe "across a primary restart" do
    defp hang_agent(ctx, hello_ok, overrides \\ []) do
      alias Archeto.NodeAgent.Runs

      stub = Path.join(ctx.home, "stub")
      podman = ArchetoWeb.StubPodman.install(stub)
      ArchetoWeb.StubPodman.write_mode(stub, "hang")
      rt = Path.join(ctx.home, "rt")
      File.mkdir_p!(rt)
      cli = Path.join(ctx.home, "claude")
      File.write!(cli, "#!/bin/sh\n")
      File.chmod!(cli, 0o755)

      for spec <- Runs.child_specs(), do: start_supervised!(spec)
      Application.put_env(:archeto_web, :fake_node_hello_ok, hello_ok)

      {_conn, config} =
        start_agent(
          ctx,
          [
            live_runs_fun: &Runs.inventory/0,
            run_opts: [
              podman: podman,
              runtime_dir: rt,
              require_tmpfs: false,
              image_fun: fn _image, _opts -> :ok end,
              files_fun: fn _sha, _name -> {:ok, cli} end,
              delegated_fun: fn -> ["memory", "pids", "cpu"] end
            ]
          ] ++ overrides
        )

      {config, stub}
    end

    defp place_hanging!(config, run) do
      alias Archeto.NodeAgent.Runs

      spec = %{
        "version" => 1,
        "run" => run,
        "name" => "arb-#{run}",
        "image" => %{
          "tag" => "localhost/arbiter-dev/beam:abc123",
          "ref" => "reg.example/r/worker@sha256:" <> String.duplicate("a", 64)
        },
        "cwd" => "/work/tree",
        "mounts" => [
          %{"kind" => "worktree", "path" => "/work/tree"},
          %{"kind" => "home", "path" => "/work/home"},
          %{"kind" => "config_dir", "path" => "/work/config"},
          %{"kind" => "tmp", "path" => "/work/tmp"}
        ],
        "env" => %{},
        "secrets" => %{},
        "limits" => %{"memory" => "1g"},
        "command" => ["claude", "--print"]
      }

      opts = [config: config, sink: self(), node_id: config.node_id] ++ config.run_opts
      assert {:ok, ^run} = Runs.assign(spec, opts)
      assert_receive {:run_push, ^run, "run.ready", _}, ArchetoWeb.Test.Timing.scale(5_000)
    end

    defp refused(run) do
      assert_receive {:fake_node, :unexpected, {"adopt.refused", %{"run" => ^run} = refusal}},
                     5_000

      refusal["reason"]
    end

    test "adopt is passed on only for a run this connection's hello_ok held, and only once",
         ctx do
      alias Archeto.NodeAgent.Runs
      for spec <- Runs.child_specs(), do: start_supervised!(spec)

      Application.put_env(:archeto_web, :fake_node_hello_ok, %{
        "hb_interval" => 0.03,
        "fence_after" => 60,
        "runs" => %{"held1" => "hold", "held2" => "hold", "known1" => "known"}
      })

      start_agent(ctx)
      assert_receive {:fake_node, :channel, channel}, ArchetoWeb.Test.Timing.scale(5_000)
      assert_receive {:fake_node, :hello, _}, ArchetoWeb.Test.Timing.scale(5_000)

      # a held run goes on to the run table (no process for it here, so: gone)
      send(channel, {:push, "adopt", %{"run" => "held1"}})
      assert refused("held1") == "gone"

      # the same run again, a run the primary knows, a run it never named: refused untouched
      for run <- ["held1", "known1", "stranger"] do
        send(channel, {:push, "adopt", %{"run" => run}})
        assert refused(run) == "not_held"
      end

      # a hold belongs to the connection whose hello_ok gave it
      Application.put_env(:archeto_web, :fake_node_hello_ok, %{
        "hb_interval" => 0.03,
        "fence_after" => 60
      })

      flush_fake_node()
      FakeNode.Endpoint.broadcast("node_socket:fake", "disconnect", %{})
      assert_receive {:fake_node, :channel, channel}, ArchetoWeb.Test.Timing.scale(5_000)
      assert_receive {:fake_node, :hello, _}, ArchetoWeb.Test.Timing.scale(5_000)

      send(channel, {:push, "adopt", %{"run" => "held2"}})
      assert refused("held2") == "not_held"
    end

    test "with no socket, the agent fences its runs restart_grace after the last ack", ctx do
      {config, stub} =
        hang_agent(ctx, %{"hb_interval" => 0.03, "fence_after" => 60, "restart_grace" => 0.3})

      assert_receive {:fake_node, :hello, _}, ArchetoWeb.Test.Timing.scale(5_000)
      wait_until(fn -> status(config)["state"] == "ready" end)
      place_hanging!(config, "g1")

      # the primary goes away (a restart closes the socket)
      stop_supervised!(FakeNode.Endpoint)

      wait_until(fn ->
        stub_calls(stub) =~ "rm --force --ignore --time 0 arb-g1"
      end)

      assert status(config)["fenced_at"] != nil
      wait_until(fn -> Archeto.NodeAgent.Run.info("g1")["state"] == "exited" end)
    end

    # bd-7tjl2e (K8S-15 drill): every failed reconnect after the deadline re-armed the grace
    # timer with a zero delay, so the fence ran again on each attempt ("fenced" logged twice
    # per outage on k3d). One outage fences once; the next `hello_ok` re-arms it.
    test "the restart-grace fence runs once per outage, not on every failed reconnect", ctx do
      {config, _stub} =
        hang_agent(ctx, %{"hb_interval" => 0.03, "fence_after" => 60, "restart_grace" => 0.3})

      assert_receive {:fake_node, :hello, _}, ArchetoWeb.Test.Timing.scale(5_000)
      wait_until(fn -> status(config)["state"] == "ready" end)
      place_hanging!(config, "g3")

      stop_supervised!(FakeNode.Endpoint)
      wait_until(fn -> status(config)["fenced_at"] != nil end)
      fenced_at = status(config)["fenced_at"]
      attempt = status(config)["attempt"]

      # The primary is back but refuses the node (a wrong credential: the socket opens and is
      # then lost, the path that re-armed the timer). Two such failures; neither fences again.
      Application.put_env(:archeto_web, :fake_node_token, "arbn_node123.wrong")
      start_supervised!(FakeNode.endpoint_spec(port: ctx.port))
      wait_until(fn -> status(config)["attempt"] >= attempt + 2 end)
      assert status(config)["fenced_at"] == fenced_at
    end

    test "a socket that comes back within restart_grace leaves the runs running", ctx do
      {config, stub} =
        hang_agent(ctx, %{"hb_interval" => 0.03, "fence_after" => 60, "restart_grace" => 0.8})

      assert_receive {:fake_node, :hello, _}, ArchetoWeb.Test.Timing.scale(5_000)
      wait_until(fn -> status(config)["state"] == "ready" end)
      place_hanging!(config, "g2")

      stop_supervised!(FakeNode.Endpoint)
      start_supervised!(FakeNode.endpoint_spec(port: ctx.port))
      assert_receive {:fake_node, :hello, _}, ArchetoWeb.Test.Timing.scale(5_000)

      # well past the grace the first disconnect would have run out at: nothing was fenced
      refute_receive {:run_push, "g2", "exit", _}, 1_200
      refute stub_calls(stub) =~ "rm --force"
      assert Archeto.NodeAgent.Run.info("g2")["state"] == "running"
    end
  end

  describe "version skew" do
    defp tarball(version) do
      dir = Path.join(System.tmp_dir!(), "arb-conn-tar-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(dir, "arbiter/bin"))
      File.write!(Path.join(dir, "arbiter/bin/archeto"), "#!/bin/sh\necho #{version}\n")
      out = dir <> ".tar.gz"

      :ok =
        :erl_tar.create(
          String.to_charlist(out),
          [
            {~c"arbiter/bin/archeto", String.to_charlist(Path.join(dir, "arbiter/bin/archeto"))}
          ],
          [:compressed]
        )

      File.rm_rf!(dir)
      out
    end

    test "hello_ok carrying upgrade{version, sha256} downloads, flips current and restarts",
         ctx do
      path = tarball("2.0.0")
      on_exit(fn -> File.rm(path) end)
      sha = :crypto.hash(:sha256, File.read!(path)) |> Base.encode16(case: :lower)

      Application.put_env(:archeto_web, :fake_node_tarball, {path, "2.0.0"})

      Application.put_env(:archeto_web, :fake_node_hello_ok, %{
        "hb_interval" => 0.03,
        "upgrade" => %{"version" => "2.0.0", "sha256" => sha}
      })

      {_conn, config} = start_agent(ctx)

      assert_receive {:fake_node, :download, "2.0.0.tar.gz"}, ArchetoWeb.Test.Timing.scale(5_000)
      assert_receive :halted, ArchetoWeb.Test.Timing.scale(5_000)

      assert File.read_link!(Path.join(ctx.home, "current")) == "releases/2.0.0"
      assert File.read!(Path.join(ctx.home, "releases/2.0.0/bin/archeto")) =~ "echo 2.0.0"
      assert File.read!(Path.join(ctx.home, "upgrade.pending")) =~ "to=2.0.0"
      assert status(config)["agent_version"] == "1.0.0"
    end

    test "a hello_ok upgrade to the version already running is ignored", ctx do
      Application.put_env(:archeto_web, :fake_node_hello_ok, %{
        "hb_interval" => 0.03,
        "upgrade" => %{"version" => "1.0.0", "sha256" => String.duplicate("0", 64)}
      })

      start_agent(ctx)
      assert_receive {:fake_node, :hb, %{"seq" => 2}}, ArchetoWeb.Test.Timing.scale(5_000)
      refute_received :halted
      refute_received {:fake_node, :download, _}
    end

    test "a checksum mismatch leaves current alone, keeps heartbeating and reports the failure",
         ctx do
      path = tarball("2.0.0")
      on_exit(fn -> File.rm(path) end)
      Application.put_env(:archeto_web, :fake_node_tarball, {path, "2.0.0"})

      Application.put_env(:archeto_web, :fake_node_hello_ok, %{
        "hb_interval" => 0.03,
        "upgrade" => %{"version" => "2.0.0", "sha256" => String.duplicate("0", 64)}
      })

      {_conn, config} = start_agent(ctx)

      wait_until(fn -> get_in(status(config), ["upgrade", "state"]) == "failed" end)
      assert File.read_link!(Path.join(ctx.home, "current")) == "releases/1.0.0"
      assert get_in(status(config), ["upgrade", "error"]) =~ "sha256_mismatch"
      refute_received :halted
      assert_receive {:fake_node, :hb, %{"seq" => 3}}, ArchetoWeb.Test.Timing.scale(5_000)
    end

    test "the first hello_ok after an upgrade confirms it", ctx do
      File.write!(Path.join(ctx.home, "upgrade.pending"), "from=releases/0.9.0\nto=1.0.0\nat=1\n")
      start_agent(ctx)

      assert_receive {:fake_node, :hello, _}, ArchetoWeb.Test.Timing.scale(5_000)
      wait_until(fn -> File.exists?(Path.join(ctx.home, "confirmed")) end)
      refute File.exists?(Path.join(ctx.home, "upgrade.pending"))
    end
  end

  # K14: a backend that answers an `assign` with the k8s controller's refusal shape
  # (`{:refuse, reason, detail}`); everything else is the machine's.
  defmodule RefusingBackend do
    @moduledoc false
    alias Archeto.NodeAgent.Backend.Podman

    def start_run(%{spec: %{"run" => run}}) do
      case run do
        "full" ->
          {:error, {:refuse, :no_capacity, "2 of max_concurrent 2 runs already hold a slot"}}

        "broken" ->
          {:error, {:refuse, :bad_spec, "{:unknown_mount_kind, \"nfs\"}"}}

        _ ->
          {:error, :already_running}
      end
    end

    def attach(run) do
      send(Application.get_env(:archeto_web, :fake_node_test_pid), {:backend_attach, run})
      :ok
    end

    defdelegate hello(config, readiness), to: Podman
    defdelegate heartbeat(config, seq), to: Podman
    defdelegate attach_all(skip), to: Podman
    defdelegate detach_all(), to: Podman
    defdelegate fence_all(), to: Podman
    defdelegate inventory(), to: Podman
    defdelegate readiness(), to: Podman
    defdelegate capacity(), to: Podman
  end

  describe "an assign the backend refuses (K14)" do
    test "goes back as run.refused with the backend's reason and detail", ctx do
      start_agent(ctx, backend: RefusingBackend)
      assert_receive {:fake_node, :channel, channel}, ArchetoWeb.Test.Timing.scale(5_000)
      assert_receive {:fake_node, :hello, _}, ArchetoWeb.Test.Timing.scale(5_000)

      send(channel, {:push, "assign", %{"run" => "full", "spec" => %{}}})

      assert_receive {:fake_node, :unexpected,
                      {"run.refused",
                       %{
                         "run" => "full",
                         "reason" => "no_capacity",
                         "detail" => "2 of max_concurrent 2 runs already hold a slot"
                       }}},
                     5_000

      send(channel, {:push, "assign", %{"run" => "broken", "spec" => %{}}})

      assert_receive {:fake_node, :unexpected,
                      {"run.refused", %{"run" => "broken", "reason" => "bad_spec"}}},
                     5_000
    end

    test "a repeated assign asks the backend to say again where the run is", ctx do
      start_agent(ctx, backend: RefusingBackend)
      assert_receive {:fake_node, :channel, channel}, ArchetoWeb.Test.Timing.scale(5_000)
      assert_receive {:fake_node, :hello, _}, ArchetoWeb.Test.Timing.scale(5_000)

      send(channel, {:push, "assign", %{"run" => "again", "spec" => %{}}})
      assert_receive {:backend_attach, "again"}, ArchetoWeb.Test.Timing.scale(5_000)
    end
  end

  # bd-z516ip: the second barrier. Whatever produced it, a frame the primary will not take
  # must not be sent again on every reconnect, closing the socket for every run each time.
  defmodule ResendingBackend do
    @moduledoc false
    # Like the cluster's followers: on every attach each run sends again what it holds.
    alias Archeto.NodeAgent.Backend.Podman

    def attach_all(_skip) do
      for {run, frame} <- Application.get_env(:archeto_web, :resend_frames, []),
          do: send(self(), {:run_push, run, "stdout", {:binary, frame}})

      :ok
    end

    defdelegate hello(config, readiness), to: Podman
    defdelegate heartbeat(config, seq), to: Podman
    defdelegate detach_all(), to: Podman
    defdelegate fence_all(), to: Podman
    defdelegate inventory(), to: Podman
    defdelegate readiness(), to: Podman
    defdelegate capacity(), to: Podman
  end

  describe "a frame the primary will not take" do
    alias Archeto.Nodes.StdoutFrame

    setup do
      on_exit(fn -> Application.delete_env(:archeto_web, :resend_frames) end)
    end

    defp stdout_from_primary(timeout \\ 5_000) do
      assert_receive {:fake_node, :unexpected, {"stdout", {:binary, frame}}},
                     ArchetoWeb.Test.Timing.scale(timeout)

      {:ok, run, position, bytes} = StdoutFrame.decode(frame)
      {run, position, bytes}
    end

    test "over the 1 MiB limit is never sent: a marker goes in its place", ctx do
      {conn, _config} = start_agent(ctx)
      assert_receive {:fake_node, :hello, _}, ArchetoWeb.Test.Timing.scale(5_000)
      wait_until(fn -> Connection.info(conn).phase == :ready end)
      client = :sys.get_state(conn).client
      big = StdoutFrame.encode_cursor("run-big", "c1", :binary.copy("x", 1_300_000))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          send(conn, {:run_push, "run-big", "stdout", {:binary, big}})

          assert {"run-big", {:cursor, "c1"}, marker} = stdout_from_primary()
          assert marker =~ "dropped 1300000 bytes"
          assert byte_size(marker) < 1_000
        end)

      assert log =~ "run-big"
      assert log =~ ~r/13\d{5} bytes/

      ok = StdoutFrame.encode_cursor("run-ok", "c2", "still here\n")
      send(conn, {:run_push, "run-ok", "stdout", {:binary, ok}})
      assert {"run-ok", {:cursor, "c2"}, "still here\n"} = stdout_from_primary()
      assert :sys.get_state(conn).client == client
    end

    test "closed with 1009 for it, is sent three times and then replaced", ctx do
      start_supervised!(FakeNode.endpoint_spec(endpoint: FakeNode.SmallEndpoint))

      Application.put_env(:archeto_web, :resend_frames, [
        {"run-big", StdoutFrame.encode_cursor("run-big", "c1", :binary.copy("x", 300_000))},
        {"run-ok", StdoutFrame.encode_cursor("run-ok", "c2", "still here\n")}
      ])

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          start_agent(%{ctx | port: FakeNode.port(FakeNode.SmallEndpoint)},
            backend: ResendingBackend
          )

          assert {"run-big", {:cursor, "c1"}, marker} = stdout_from_primary(15_000)
          assert marker =~ "dropped 300000 bytes"
          assert {"run-ok", {:cursor, "c2"}, "still here\n"} = stdout_from_primary()
        end)

      # three closes, then the connection that carries the marker stays up
      for _ <- 1..4, do: assert_received({:fake_node, :joined, _})
      refute_receive {:fake_node, :joined, _}, 500

      assert length(Regex.scan(~r/closed the socket \(1009/, log)) == 3
      assert log =~ ~r/1009.*run-big.*3000\d\d bytes/
    end
  end

  defp flush_fake_node do
    receive do
      {:fake_node, _, _} -> flush_fake_node()
    after
      0 -> :ok
    end
  end

  # The stand-in podman creates `calls` on its first invocation; polling before then
  # (a slow runner) must read "nothing yet", not raise.
  defp stub_calls(stub) do
    case File.read(Path.join(stub, "calls")) do
      {:ok, calls} -> calls
      {:error, :enoent} -> ""
    end
  end

  defp wait_until(fun, tries \\ 200) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not met in time")
      true -> Process.sleep(25) && wait_until(fun, tries - 1)
    end
  end
end
