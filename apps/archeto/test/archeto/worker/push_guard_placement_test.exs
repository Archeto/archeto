defmodule Archeto.Worker.PushGuardPlacementTest do
  @moduledoc """
  GH #1991: the push guard (GH #1448) reaches the agent in every placement, not
  only a spawn on this host: a cluster pod (run spec, boot bundle, `seed`, the
  entry wrapper), local podman and the bwrap jail.
  """
  # async: false: global node registry, Application env, real worker processes.
  use Archeto.DataCase, async: false

  alias Archeto.Agents.SecurityPolicy
  alias Archeto.MCP.{AgentConfig, Scope}
  alias Archeto.NodeAgent.K8s.PodScripts
  alias Archeto.NodeAgent.PodRuntimeHarness, as: H
  alias Archeto.NodeAgent.RunSpec
  alias Archeto.Nodes
  alias Archeto.Nodes.{Registry, Session}
  alias Archeto.Test.{GitFixture, JailProbe}
  alias Archeto.Worker
  alias Archeto.Worker.{ClaudeSession, CliSetFixture, Jail, PrivateClone}

  @moduletag :capture_log

  @bwrap_skip JailProbe.skip_reason(Jail.probe())

  setup do
    put_app_env(:archeto, :node_placement,
      placement_timeout_ms: 2_000,
      ack_timeout_ms: 3_600_000,
      pending_timeout_ms: 3_600_000
    )

    put_app_env(:archeto, :worker_container_available, true)
    put_app_env(:archeto, :worker_container_network_available, true)
    put_app_env(:archeto, :worker_container_image, nil)

    on_exit(fn ->
      for {pid, _} <- Registry.list(),
          do: Archeto.ProcessTeardown.stop_child(Archeto.Nodes.SessionSupervisor, pid)
    end)

    ctx = GitFixture.forge_and_checkout(%{"README.md" => "readme\n"})
    {:ok, clone} = PrivateClone.create(ctx.checkout, "feature/bd-er8fcw", "main")

    dir = Path.join(ctx.root, "scratch")
    File.mkdir_p!(dir)

    # `ClaudeSession.start` resolves `claude` on this host whatever the placement;
    # CI has no such binary.
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    File.write!(Path.join(bin, "claude"), "#!/bin/sh\nexit 0\n")
    File.chmod!(Path.join(bin, "claude"), 0o755)
    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)
    on_exit(fn -> System.put_env("PATH", path) end)

    proxy = Path.join(dir, "proxy.sock")
    bridge = Path.join(dir, "arb.sock")
    File.write!(proxy, "")
    File.write!(bridge, "")

    token = Scope.mint_worker(%{id: "bd-pod", workspace_id: "ws-pod"}, "widget")

    :ok =
      AgentConfig.Claude.write_mcp_config(clone,
        mcp_url: "http://127.0.0.1:4848/mcp",
        scope_token: token
      )

    egress = fn _opts ->
      {:ok, [proxy_socket: proxy, proxy_port: 41_001, bridges: [{41_002, bridge}]], "rtest"}
    end

    container_opts =
      [
        security:
          SecurityPolicy.merge(SecurityPolicy.base(), %{"sandbox" => %{"backend" => "podman"}}),
        image: "localhost/arb-test/claude:1",
        egress: egress,
        arb_token: token
      ] ++ CliSetFixture.put(Path.join(dir, "cli"))

    %{clone: clone, dir: dir, token: token, container_opts: container_opts}
  end

  defp start_worker do
    task_id = "push-guard-place-#{System.unique_integer([:positive])}"
    {:ok, pid} = Worker.start(task_id: task_id, repo: "arbiter")
    on_exit(fn -> Archeto.Test.ProcessCleanup.stop(pid, :normal) end)
    {task_id, pid}
  end

  # A cluster node that takes the `assign` and never answers: the spec is what
  # the test is after, so the placement is left to time out.
  defp assigned_spec(ctx) do
    {:ok, %{token: join}} = Nodes.mint_join_token([name: "mesaana"], "operator:test")
    {:ok, %{node: node}} = Nodes.redeem_join_token(join)

    hello = %{
      "agent_version" => "1.2.3",
      "proto" => 1,
      "kind" => "cluster",
      "caps" => %{"backend" => "k8s", "limits" => "pod", "image" => "registry"},
      "capacity" => %{"ceiling" => 6},
      "runs" => []
    }

    put_app_env(:archeto, :node_primary_version, "1.2.3")
    {:ok, %{pid: session}} = Registry.attach(node, self(), hello, tick_ms: :infinity)

    publish = fn _ ->
      {:ok, %{ref: "registry.example.com/arbiter/worker@sha256:" <> String.duplicate("a", 64)}}
    end

    {_task_id, pid} = start_worker()

    assert {:error, _} =
             ClaudeSession.start(
               ctx.container_opts ++
                 [
                   owner: pid,
                   worktree_path: ctx.clone,
                   command: ["claude", "--print", "the prompt"],
                   provider: "claude",
                   node: Map.put(node, :caps, hello["caps"]),
                   publish: [stub: publish],
                   podman: "/usr/bin/podman"
                 ]
             )

    assert_receive {:node_session, {:push, "assign", %{"spec" => spec}}}, 10_000
    assert Process.alive?(session)
    _ = Session.snapshot(session)
    spec |> Jason.encode!() |> Jason.decode!()
  end

  defp worktree_mount(spec), do: Enum.find(spec["mounts"], &(&1["kind"] == "worktree"))

  defp guard_hooks_dir(env) do
    assert env["GIT_CONFIG_COUNT"], "no GIT_CONFIG_COUNT in the spawn env"

    index =
      Enum.find(0..(String.to_integer(env["GIT_CONFIG_COUNT"]) - 1), fn i ->
        env["GIT_CONFIG_KEY_#{i}"] == "core.hooksPath"
      end)

    assert index, "no core.hooksPath among the GIT_CONFIG_* entries"
    env["GIT_CONFIG_VALUE_#{index}"]
  end

  describe "a run placed on a cluster node" do
    test "the run spec carries the guard even with no git credential to push with", ctx do
      spec = assigned_spec(ctx)
      env = Map.merge(spec["env"], spec["secrets"])

      hooks_dir = guard_hooks_dir(env)
      assert hooks_dir == Path.join(ctx.clone, ".arbiter/git-hooks")

      relative = Path.relative_to(hooks_dir, ctx.clone) <> "/pre-push"
      assert hook = worktree_mount(spec)["files"][relative]
      assert Base.decode64!(hook) =~ "push refused"

      assert {:ok, _} = RunSpec.validate(spec)
    end

    # Linux-only: the pod init-container scripts (priv/k8s_pod) use GNU coreutils flags and only run in the Linux worker image
    @tag :linux
    test "after seed and the entry wrapper, the agent's own push is refused", ctx do
      spec = assigned_spec(ctx)
      # not `ctx.tmp_dir`: the test name puts a quote in it, which the entry script cannot source
      tmp = Path.join(ctx.dir, "pod")
      File.mkdir_p!(tmp)
      fixture = H.fixture!(tmp)

      channel =
        H.start!(tmp, fixture, %{
          "mounts" => [%{worktree_mount(spec) | "path" => ctx.clone}],
          "cwd" => ctx.clone,
          "secrets" => spec["secrets"]
        })

      dirs = for name <- ~w(run work scratch), into: %{}, do: {name, Path.join(tmp, name)}
      Enum.each(Map.values(dirs), &File.mkdir_p!/1)

      pod_env =
        H.scrub_pod_env() ++
          [
            {"ARB_RUN_DIR", dirs["run"]},
            {"ARB_CA_FILE", channel.ca_file},
            {"ARB_WORK_ROOT", dirs["work"]},
            {"ARB_BRIDGE_ADDR", "localhost"},
            {"ARB_CHANNEL_PORT", Integer.to_string(channel.port)},
            {"ARB_BOOT_NONCE", channel.nonce},
            {"ARB_RUN", H.run_id()},
            {"ARB_SEED_LAYER", Path.join(tmp, "no-seed-layer")},
            {"ARB_BIN_DIR", Path.dirname(H.script("seed"))},
            {"TMPDIR", dirs["scratch"]},
            {"HOME", dirs["scratch"]}
          ]

      assert {_, 0} =
               System.cmd(H.shell(), [H.script("seed")], env: pod_env, stderr_to_stdout: true)

      # A pod mounts the seeded tree at the primary's own path, with none of the
      # primary's files behind it.
      File.rm_rf!(ctx.clone)
      File.cp_r!(Path.join(dirs["work"], "wt"), ctx.clone)

      env_file = Path.join(dirs["run"], "env")
      entry = Path.join(tmp, "entry.sh")
      File.write!(entry, String.replace(PodScripts.entry(), PodScripts.env_file(), env_file))

      remote = Path.join(tmp, "remote.git")
      H.git!(tmp, ["init", "-q", "--bare", remote])

      agent = """
      cd "$1" || exit 9
      git remote add target "$2"
      git config user.email t@t; git config user.name t
      echo ok > ok.txt; git add ok.txt; git commit -q -m ok
      git push -q target HEAD:refs/heads/clean; echo "clean=$?"
      git add -f .mcp.json; git commit -q -m config
      git push target HEAD:refs/heads/config; echo "config=$?"
      git reset -q --hard HEAD~1
      printf '%s\\n' "$ARB_TOKEN" > notes.txt; git add notes.txt; git commit -q -m token
      git push target HEAD:refs/heads/token; echo "token=$?"
      """

      # The entry wrapper sources the secrets, deletes the file, then execs the agent.
      {out, 0} =
        System.cmd(H.shell(), [entry, "sh", "-c", agent, "sh", ctx.clone, remote],
          env:
            H.scrub_pod_env() ++
              for({k, _} <- System.get_env(), String.starts_with?(k, "GIT_"), do: {k, nil}) ++
              [{"HOME", dirs["scratch"]}],
          stderr_to_stdout: true
        )

      refute File.exists?(env_file)
      assert out =~ "clean=0"
      assert out =~ "adds .mcp.json"
      assert out =~ "config=1"
      assert out =~ "token=1"
      refute out =~ ctx.token
      assert H.git!(remote, ["for-each-ref", "--format=%(refname)"]) == "refs/heads/clean\n"
    end
  end

  describe "a local podman run" do
    test "names the hooks path with -e and mounts the directory that holds it", ctx do
      log = Path.join(ctx.dir, "podman")
      podman = Path.join(ctx.dir, "fake-podman")

      File.write!(podman, """
      #!/bin/sh
      printf '%s\\n' "$@" > '#{log}.args'
      env > '#{log}.env'
      mv '#{log}.env' '#{log}.done'
      """)

      File.chmod!(podman, 0o755)
      put_app_env(:archeto, :worker_container_runner, fn _, _, _ -> {"", 0} end)

      {task_id, pid} = start_worker()
      Phoenix.PubSub.subscribe(Archeto.PubSub, "worker:" <> task_id)

      assert {:ok, _} =
               ClaudeSession.start(
                 ctx.container_opts ++
                   [
                     owner: pid,
                     worktree_path: ctx.clone,
                     command: ["claude", "--print", "the prompt"],
                     provider: "claude",
                     podman: podman
                   ]
               )

      assert_receive {:worker_exited, ^task_id, 0}, 10_000

      args = log |> Kernel.<>(".args") |> File.read!() |> String.split("\n")

      env =
        (log <> ".done")
        |> File.read!()
        |> String.split("\n")
        |> Map.new(fn line ->
          [k | v] = String.split(line, "=", parts: 2)
          {k, List.first(v)}
        end)

      hooks_dir = guard_hooks_dir(env)

      passed = for ["-e", name] <- Enum.chunk_every(args, 2, 1), do: name

      for name <- ~w(GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 ARB_TOKEN),
          do: assert(name in passed)

      # mounted at its own path, so the value names the same file inside
      mounted =
        for ["-v", spec] <- Enum.chunk_every(args, 2, 1),
            [source, dest | _] = String.split(spec, ":"),
            source == dest,
            do: dest

      assert Enum.any?(mounted, &String.starts_with?(hooks_dir, &1 <> "/"))
      assert File.stat!(Path.join(hooks_dir, "pre-push")).mode |> Bitwise.band(0o111) != 0
    end
  end

  describe "a bwrap-jailed run" do
    # Linux-only: `Jail.wrap/2` reads the host's /proc to build the argv.
    @describetag :linux

    # The jail passes the spawn env through (no `--clearenv`) and binds the run
    # TMPDIR's root, where the hooks live. A stand-in for `bwrap` runs what
    # follows `--`, so this holds on a host that has no user namespaces.
    test "keeps the guard in the agent's env and its hooks dir bound", ctx do
      {root, repo, script} = jail_repo()
      {:ok, [_bwrap | args]} = jail_argv(repo, root, script)

      refute "--clearenv" in args
      refute Enum.any?(args, &String.starts_with?(&1, "GIT_CONFIG_"))

      fake = Path.join(ctx.dir, "fake-bwrap")

      File.write!(fake, """
      #!/bin/sh
      while [ "$1" != "--" ]; do shift; done
      shift
      exec "$@"
      """)

      File.chmod!(fake, 0o755)
      {out, hooks_dir} = run_jailed(repo, [fake | args])

      assert out =~ "arbiter: push refused"
      refute out =~ "push status 0"

      assert Enum.any?(Enum.chunk_every(args, 3, 1), fn
               ["--bind-try", source, source] -> String.starts_with?(hooks_dir, source <> "/")
               ["--bind", source, source] -> String.starts_with?(hooks_dir, source <> "/")
               _ -> false
             end)
    end

    if @bwrap_skip, do: @tag(skip: @bwrap_skip)

    test "the jailed agent's push of the injected config is refused" do
      {root, repo, script} = jail_repo()
      {:ok, argv} = jail_argv(repo, root, script)
      {out, _hooks_dir} = run_jailed(repo, argv)

      assert out =~ "arbiter: push refused"
      refute out =~ "push status 0"
    end
  end

  # Not under /tmp: the jail mounts its own tmpfs there.
  defp jail_repo do
    root =
      Path.join(
        Archeto.Config.Paths.scratch_root(),
        "push-guard-jail-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    ctx = GitFixture.forge_and_checkout(%{"README.md" => "readme\n"}, parent: root)
    repo = ctx.checkout
    GitFixture.git!(repo, ["checkout", "-q", "-b", "feat"])
    File.write!(Path.join(repo, ".mcp.json"), ~s({"mcpServers":{}}\n))

    script = """
    git config --get core.hooksPath
    git add -f .mcp.json
    git commit -q -m config
    git push origin HEAD:refs/heads/feat
    echo "push status $?"
    """

    {ctx.forge, repo, script}
  end

  defp jail_argv(repo, forge, script),
    do: Jail.wrap(["sh", "-c", script], worktree: repo, writable_paths: [forge])

  defp run_jailed(repo, argv) do
    {task_id, pid} = start_worker()
    Phoenix.PubSub.subscribe(Archeto.PubSub, "worker:" <> task_id)

    assert {:ok, _} = ClaudeSession.start(owner: pid, worktree_path: repo, command: argv)
    assert_receive {:worker_exited, ^task_id, 0}, 30_000

    lines = Worker.state(pid).meta.output_lines
    hooks_dir = Enum.find(lines, &String.ends_with?(&1, ".arb-git-hooks"))
    assert hooks_dir, Enum.join(lines, "\n")
    {Enum.join(lines, "\n"), hooks_dir}
  end
end
