defmodule Archeto.Worker.OfflineCommandTest do
  @moduledoc """
  bd-766yji: the offline, credential-free command runner, host and podman
  backends. `bwrap` and `podman` are stand-ins (`Archeto.Test.OfflineFakes`);
  the real ones are exercised by `jail_test.exs` and
  `offline_command_podman_test.exs`.
  """

  # async: false — sets application and OS env the runner reads.
  use ExUnit.Case, async: false

  alias Archeto.Test.OfflineFakes
  alias Archeto.Worker.OfflineCommand

  @moduletag :linux

  setup do
    uniq = "#{System.pid()}-#{System.unique_integer([:positive])}"
    base = Path.join(Archeto.Config.Paths.scratch_root(), "offline-test-#{uniq}")
    File.mkdir_p!(base)

    checkout =
      OfflineFakes.repo!(Path.join(base, "checkout"), %{
        "lib/a.ex" => "a\n",
        "sub/file" => "x\n"
      })

    keys = [:worker_jail_available, :worker_jail_bwrap, :worker_container_available]
    prev = Map.new(keys, &{&1, Application.fetch_env(:archeto, &1)})

    on_exit(fn ->
      for {key, value} <- prev do
        case value do
          {:ok, v} -> Application.put_env(:archeto, key, v)
          :error -> Application.delete_env(:archeto, key)
        end
      end

      System.delete_env("ARB_OFFLINE_TEST_TOKEN")
      File.rm_rf!(base)
    end)

    bin = Path.join(base, "bin")
    {:ok, base: base, checkout: checkout, bin: bin}
  end

  defp jail!(bin, fake \\ &OfflineFakes.bwrap!/1) do
    Application.put_env(:archeto, :worker_jail_available, true)
    Application.put_env(:archeto, :worker_jail_bwrap, fake.(bin))
  end

  defp host(checkout, command, extra \\ %{}) do
    OfflineCommand.run(
      Map.merge(%{checkout: checkout, command: command, timeout_s: 20, placement: :host}, extra),
      hide_repos: []
    )
  end

  defp argv(bin), do: OfflineFakes.argv(Path.join(bin, "bwrap.argv"))

  describe "request validation" do
    test "an empty command, a bad limit, a missing checkout or an unknown placement", ctx do
      jail!(ctx.bin)

      assert {:unavailable, {:bad_request, :command}} = host(ctx.checkout, "")
      assert {:unavailable, {:bad_request, :command}} = host(ctx.checkout, "a\0b")

      assert {:unavailable, {:bad_request, :timeout_s}} =
               host(ctx.checkout, "true", %{timeout_s: 0})

      assert {:unavailable, {:bad_request, :checkout}} =
               host(Path.join(ctx.base, "nope"), "true")

      assert {:unavailable, {:bad_request, :placement}} =
               host(ctx.checkout, "true", %{placement: :somewhere})
    end

    test "a cwd that leaves the checkout is refused and nothing runs", ctx do
      jail!(ctx.bin)
      File.ln_s!(ctx.base, Path.join(ctx.checkout, "out"))

      for cwd <- ["..", "../x", "/etc", "out", "sub/../..", "nope"] do
        assert {:unavailable, {:bad_cwd, ^cwd}} = host(ctx.checkout, "true", %{cwd: cwd})
      end

      refute File.exists?(Path.join(ctx.bin, "bwrap.argv"))
    end
  end

  # In a release, the server's PATH leads with the release's own `erl` and friends,
  # and RELEASE_* would point a child BEAM at this node (bd-2oelme).
  describe "a release server's environment" do
    setup ctx do
      root = Path.join(ctx.base, "release")
      File.mkdir_p!(Path.join(root, "bin"))
      prev = Map.new(["PATH", "RELEASE_ROOT"], &{&1, System.get_env(&1)})

      on_exit(fn ->
        for {name, value} <- prev do
          if value, do: System.put_env(name, value), else: System.delete_env(name)
        end
      end)

      System.put_env("RELEASE_ROOT", root)
      System.put_env("PATH", Path.join(root, "bin") <> ":" <> prev["PATH"])
      %{root: root}
    end

    test "does not reach the command or the sandbox client on the host", ctx do
      jail!(ctx.bin)

      assert {:ok, %{exit_status: 0, output: output}} =
               host(ctx.checkout, ~S(echo "$PATH|${RELEASE_ROOT:-unset}"))

      refute output =~ ctx.root
      assert output =~ "|unset"
      refute File.read!(Path.join(ctx.bin, "bwrap.env")) =~ ctx.root
    end
  end

  describe "host jail" do
    test "without bubblewrap it answers :no_sandbox and does not run the command", ctx do
      Application.put_env(:archeto, :worker_jail_available, false)
      ran = Path.join(ctx.base, "ran")

      assert {:unavailable, :no_sandbox} = host(ctx.checkout, "touch #{ran}")
      refute File.exists?(ran)
    end

    test "no policy or override makes it run unsandboxed", ctx do
      ran = Path.join(ctx.base, "ran")
      Application.put_env(:archeto, :worker_jail_available, false)
      workspace = %{config: %{"security" => %{"sandbox" => %{"enabled" => false}}}}

      assert {:unavailable, :no_sandbox} =
               host(ctx.checkout, "touch #{ran}", %{workspace: workspace})

      # An override that claims the jail works cannot make a broken bwrap run it either.
      jail!(ctx.bin, &OfflineFakes.broken_bwrap!/1)
      assert {:unavailable, :no_sandbox} = host(ctx.checkout, "touch #{ran}")

      Application.put_env(:archeto, :worker_jail_bwrap, Path.join(ctx.base, "no-bwrap"))
      assert {:unavailable, :no_sandbox} = host(ctx.checkout, "touch #{ran}")

      refute File.exists?(ran)
    end

    test "returns exit status, output and duration", ctx do
      jail!(ctx.bin)

      assert {:ok, result} = host(ctx.checkout, "echo out; echo err >&2; exit 3")
      assert %{exit_status: 3, timed_out?: false, duration_ms: ms} = result
      assert result.output == "out\nerr\n"
      assert is_integer(ms) and ms >= 0
    end

    test "runs in the working directory inside the checkout", ctx do
      jail!(ctx.bin)

      assert {:ok, %{exit_status: 0, output: out}} = host(ctx.checkout, "pwd", %{cwd: "sub"})
      assert String.trim(out) == Path.join(ctx.checkout, "sub")
    end

    test "the environment carries none of the server's secrets", ctx do
      jail!(ctx.bin)
      System.put_env("ARB_OFFLINE_TEST_TOKEN", "server-secret-123")

      assert {:ok, %{exit_status: 0, output: out}} = host(ctx.checkout, "env")
      refute out =~ "server-secret-123"
      refute out =~ "ARB_OFFLINE_TEST_TOKEN"
      assert out =~ "HOME=/tmp/"
      assert out =~ "HEX_OFFLINE=1"
    end

    test "the argv is offline, with a read-only checkout and writable _build and deps", ctx do
      jail!(ctx.bin)
      assert {:ok, %{exit_status: 0}} = host(ctx.checkout, "true")
      argv = argv(ctx.bin)

      assert "--unshare-net" in argv
      assert "--clearenv" in argv
      assert "--unshare-pid" in argv
      assert "--die-with-parent" in argv

      ro = binds(argv, "--ro-bind")
      rw = binds(argv, "--bind") ++ binds(argv, "--bind-try")

      assert ctx.checkout in ro
      assert rw == [Path.join(ctx.checkout, "_build"), Path.join(ctx.checkout, "deps")]

      # Order: the writable directories are laid over the read-only checkout.
      assert index(argv, ["--ro-bind", ctx.checkout]) <
               index(argv, ["--bind", Path.join(ctx.checkout, "_build")])

      # No socat, no proxy, and no socket directory of the host's.
      refute Enum.any?(argv, &(&1 =~ "socat"))
      refute Enum.any?(argv, &(&1 =~ "PROXY"))
      assert "/run" in OfflineFakes.values(argv, "--tmpfs")
    end

    # bd-kl2xec: the reviewer's dependency fetch is the same jail with a network.
    test "network: :shared keeps the jail but drops the offline switches", ctx do
      jail!(ctx.bin)

      request = %{checkout: ctx.checkout, command: "env", timeout_s: 20, placement: :host}

      assert {:ok, %{exit_status: 0, output: out}} =
               OfflineCommand.run(request, hide_repos: [], network: :shared)

      argv = argv(ctx.bin)
      refute "--unshare-net" in argv
      assert "--clearenv" in argv
      assert ctx.checkout in binds(argv, "--ro-bind")
      assert Path.expand(System.user_home!()) in OfflineFakes.values(argv, "--tmpfs")
      refute out =~ "HEX_OFFLINE"
    end

    test "the operator's home is blanked", ctx do
      jail!(ctx.bin)
      assert {:ok, %{exit_status: 0}} = host(ctx.checkout, "true")

      assert Path.expand(System.user_home!()) in OfflineFakes.values(argv(ctx.bin), "--tmpfs")
    end

    test "a repo's seed paths are writable, but not one that leaves the checkout", ctx do
      jail!(ctx.bin)
      File.mkdir_p!(Path.join(ctx.checkout, "priv/static"))
      File.mkdir_p!(Path.join(ctx.base, "outside"))
      File.ln_s!(Path.join(ctx.base, "outside"), Path.join(ctx.checkout, "escape"))
      File.ln_s!(ctx.base, Path.join(ctx.checkout, "link"))

      workspace = %{
        config: %{
          "worker" => %{
            "seed_paths" => ["priv/static", "escape", "link/outside", ".git", "../x", "missing"]
          }
        }
      }

      assert {:ok, %{exit_status: 0}} = host(ctx.checkout, "true", %{workspace: workspace})
      argv = argv(ctx.bin)

      assert binds(argv, "--bind") == [
               Path.join(ctx.checkout, "_build"),
               Path.join(ctx.checkout, "deps"),
               Path.join(ctx.checkout, "priv/static")
             ]
    end

    test "untracked agent config and dotenv files are masked, tracked ones are not", ctx do
      jail!(ctx.bin)
      File.write!(Path.join(ctx.checkout, ".mcp.json"), ~s({"token": "t"}))
      File.mkdir_p!(Path.join(ctx.checkout, ".arbiter"))
      File.write!(Path.join(ctx.checkout, ".arbiter/mcp.json"), "{}")
      File.write!(Path.join(ctx.checkout, ".env"), "SECRET=1")

      File.mkdir_p!(Path.join(ctx.checkout, ".gemini"))
      File.write!(Path.join(ctx.checkout, ".gemini/settings.json"), "{}")
      OfflineFakes.git!(ctx.checkout, ["add", "-f", ".gemini/settings.json"])

      assert {:ok, %{exit_status: 0}} = host(ctx.checkout, "true")
      argv = argv(ctx.bin)
      masked = binds(argv, "--ro-bind", "/dev/null")

      assert Path.join(ctx.checkout, ".mcp.json") in masked
      assert Path.join(ctx.checkout, ".env") in masked

      # A directory with nothing tracked in it is shown empty and read-only; one
      # with tracked files keeps those.
      arbiter = Path.join(ctx.checkout, ".arbiter")
      assert arbiter in OfflineFakes.values(argv, "--remount-ro")
      refute Path.join(ctx.checkout, ".gemini") in OfflineFakes.values(argv, "--remount-ro")
      refute Path.join(ctx.checkout, ".gemini/settings.json") in masked
    end

    test "credentials in the repo's git config are not readable", ctx do
      jail!(ctx.bin)

      OfflineFakes.git!(ctx.checkout, [
        "remote",
        "add",
        "origin",
        "https://x-access-token:ghs_sekret@github.com/o/r.git"
      ])

      config = Path.join(ctx.checkout, ".git/config")

      assert {:ok, %{exit_status: 0}} = host(ctx.checkout, "true")

      # The argv binds a redacted copy over the config, after the jail's own
      # read-only bind of it (the last bind wins); the copy is gone afterwards.
      argv = argv(ctx.bin)
      sources = for ["--ro-bind", src, ^config] <- Enum.chunk_every(argv, 3, 1), do: src
      source = List.last(sources)
      refute source == config
      refute File.exists?(source)
      assert File.read!(config) =~ "ghs_sekret"
    end

    test "a config's credentials are cut out of the copy the command sees" do
      text = """
      [remote "origin"]
      \turl = https://x-access-token:ghs_a@github.com/o/r.git
      [url "https://ghs_b@github.com/"]
      \tinsteadOf = https://github.com/
      [http "https://github.com/"]
      \textraheader = AUTHORIZATION: basic c2VjcmV0
      [credential]
      \thelper = !f() { echo password=ghs_c; }; f
      [core]
      \tsshCommand = ssh -i /key
      """

      redacted = Archeto.Worker.OfflineCommand.Checkout.redact(text)

      for secret <- ~w(ghs_a ghs_b c2VjcmV0 ghs_c /key), do: refute(redacted =~ secret)
      assert redacted =~ "github.com/o/r.git"
    end

    test "the server's environment reaches neither the command nor bwrap itself", ctx do
      jail!(ctx.bin)
      System.put_env("ARB_OFFLINE_TEST_TOKEN", "server-secret-123")

      assert {:ok, %{exit_status: 0}} = host(ctx.checkout, "true")
      # bwrap's own process stays visible in the sandbox's /proc.
      refute File.read!(Path.join(ctx.bin, "bwrap.env")) =~ "server-secret-123"
    end

    test "nothing is left when the caller dies mid-run", ctx do
      jail!(ctx.bin)
      pidfile = Path.join(ctx.base, "child.pid")
      command = "sleep 30 & echo $! > #{pidfile}; wait"
      {caller, ref} = spawn_monitor(fn -> host(ctx.checkout, command, %{timeout_s: 60}) end)

      child = await_pid(pidfile, 200)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^ref, :process, ^caller, :killed}

      assert Archeto.Worker.OsProcess.gone?(child, 250)
    end

    test "a repo with test services is unavailable and nothing runs", ctx do
      jail!(ctx.bin)
      workspace = %{config: %{"worker" => %{"test_services" => ["postgres:16"]}}}

      assert {:unavailable, :needs_test_services} =
               host(ctx.checkout, "true", %{workspace: workspace})

      refute File.exists?(Path.join(ctx.bin, "bwrap.argv"))
    end

    test "a toolchain under the blanked home is bound back; the home itself is not", ctx do
      jail!(ctx.bin)
      home = Path.expand(System.user_home!())
      tool = Path.join(home, "arb-offline-tool-#{System.unique_integer([:positive])}")
      bin = Path.join(tool, "installs/1/bin")
      File.mkdir_p!(bin)
      File.mkdir_p!(Path.join(tool, "installs/1/lib"))
      path = System.get_env("PATH")

      on_exit(fn ->
        System.put_env("PATH", path)
        File.rm_rf!(tool)
      end)

      System.put_env("PATH", Enum.join([bin, home, path], ":"))

      assert {:ok, %{exit_status: 0}} = host(ctx.checkout, "true")
      exposed = OfflineFakes.values(argv(ctx.bin), "--ro-bind-try")

      assert bin in exposed
      assert Path.join(tool, "installs/1") in exposed
      refute home in exposed
      # Nothing outside a blanked directory is re-bound: the root already is.
      refute "/usr/bin" in exposed
      refute "/bin" in exposed
    end

    test "a command over its limit is stopped with its children", ctx do
      jail!(ctx.bin)
      pidfile = Path.join(ctx.base, "child.pid")

      assert {:ok, result} =
               host(ctx.checkout, "sleep 30 & echo $! > #{pidfile}; echo started; wait", %{
                 timeout_s: 1
               })

      assert %{timed_out?: true, exit_status: status} = result
      assert status in [124, 137]
      assert result.output =~ "started"
      assert result.duration_ms < 15_000

      child = pidfile |> File.read!() |> String.trim() |> String.to_integer()
      assert Archeto.Worker.OsProcess.gone?(child, 100)
    end

    test "a command that exits 124 on its own did not time out", ctx do
      jail!(ctx.bin)
      assert {:ok, %{exit_status: 124, timed_out?: false}} = host(ctx.checkout, "exit 124")
    end

    test "output is bounded to its tail", ctx do
      jail!(ctx.bin)

      assert {:ok, %{exit_status: 0, output: out}} =
               host(ctx.checkout, "head -c 600000 /dev/zero | tr '\\0' a; echo END")

      assert byte_size(out) <= 262_144
      assert String.ends_with?(out, "END\n")
    end
  end

  describe "podman" do
    setup ctx do
      Application.put_env(:archeto, :worker_container_available, true)
      {:ok, podman: OfflineFakes.podman!(ctx.bin)}
    end

    defp container(ctx, command, extra \\ %{}, opts \\ []) do
      OfflineCommand.run(
        Map.merge(
          %{checkout: ctx.checkout, command: command, timeout_s: 20, placement: :podman},
          extra
        ),
        Keyword.merge(
          [image: "localhost/repo:test", podman: ctx.podman, deps_cache: false],
          opts
        )
      )
    end

    defp run_argv(ctx), do: OfflineFakes.argv(Path.join(ctx.bin, "run.argv"))
    defp log(ctx), do: ctx.bin |> Path.join("podman.log") |> File.read!()

    test "returns exit status, output and duration", ctx do
      assert {:ok, %{exit_status: 2, output: "hi\n", timed_out?: false}} =
               container(ctx, "echo hi; exit 2")
    end

    test "a container of its own: no network, read-only checkout, nothing of an agent's", ctx do
      System.put_env("ARB_OFFLINE_TEST_TOKEN", "server-secret-123")
      assert {:ok, %{exit_status: 0}} = container(ctx, "true")
      argv = run_argv(ctx)

      assert "--network=none" in argv
      assert "--read-only" in argv
      assert "--cap-drop=all" in argv
      assert "--secret" not in argv
      assert "label=disable" in argv

      volumes = OfflineFakes.values(argv, "-v")
      assert "#{ctx.checkout}:#{ctx.checkout}:ro" in volumes
      assert "#{ctx.checkout}/_build:#{ctx.checkout}/_build:rw" in volumes
      assert "#{ctx.checkout}/deps:#{ctx.checkout}/deps:rw" in volumes
      refute Enum.any?(volumes, &(&1 =~ "/opt/arbiter/cli"))

      env = OfflineFakes.values(argv, "-e")
      refute Enum.any?(env, &(&1 =~ "server-secret-123"))
      refute Enum.any?(env, &String.starts_with?(&1, "ARB_"))
      refute Enum.any?(env, &(&1 =~ ~r/proxy/i))

      [name] = OfflineFakes.values(argv, "--name")
      assert String.starts_with?(name, "arb-offline-")
      assert log(ctx) =~ "rm --force --ignore --time 0 #{name}"
    end

    test "the container and its temp directory are gone after a timeout", ctx do
      assert {:ok, %{timed_out?: true}} = container(ctx, "echo a; sleep 30", %{timeout_s: 1})

      [name] = OfflineFakes.values(run_argv(ctx), "--name")
      assert log(ctx) =~ "rm --force --ignore --time 0 #{name}"

      [home] =
        for volume <- OfflineFakes.values(run_argv(ctx), "-v"),
            [dir, _, "rw"] <- [String.split(volume, ":")],
            Path.basename(dir) == "home",
            do: dir

      refute File.exists?(home)
    end

    test "podman's own `--timeout` outlives a server that dies", ctx do
      assert {:ok, _} = container(ctx, "true", %{timeout_s: 7})
      [limit] = OfflineFakes.values(run_argv(ctx), "--timeout")
      assert String.to_integer(limit) > 7
    end

    test "a container that did not start is unavailable, not a failed command", ctx do
      podman = OfflineFakes.broken_podman!(ctx.bin)

      assert {:unavailable, {:container_failed, message}} =
               container(ctx, "true", %{}, podman: podman)

      assert message =~ "unable to start the container"
    end

    test "podman that is not ready is unavailable", ctx do
      Application.put_env(:archeto, :worker_container_available, false)

      assert {:unavailable, {:podman_not_ready, _}} = container(ctx, "true")
      refute File.exists?(Path.join(ctx.bin, "run.argv"))
    end

    test "test services join the command's pod and are removed with it", ctx do
      workspace = %{config: %{"worker" => %{"test_services" => ["postgres:16"]}}}

      assert {:ok, %{exit_status: 0, output: out}} =
               container(ctx, "echo $DATABASE_URL", %{workspace: workspace})

      assert out =~ "127.0.0.1:5432"

      argv = run_argv(ctx)
      [pod] = OfflineFakes.values(argv, "--pod")
      refute "--network=none" in argv
      assert log(ctx) =~ "pod create --name #{pod} --network none"
      assert log(ctx) =~ "pod rm --force --ignore --time 0 #{pod}"
    end

    # The next three cover `Podman.mounts/3`, through the argv it ends up in.

    test "mounts/3: untracked secret files and dirs are shown empty, tracked ones are not", ctx do
      secrets = %{
        ".mcp.json" => ~s({"token": "t"}),
        ".env" => "SECRET=1",
        ".env.local" => "SECRET=2",
        ".claude/settings.local.json" => "{}"
      }

      for {rel, body} <- Map.put(secrets, ".arbiter/mcp.json", "{}") do
        path = Path.join(ctx.checkout, rel)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, body)
      end

      File.write!(Path.join(ctx.checkout, ".npmrc"), "registry=https://example.invalid\n")
      OfflineFakes.git!(ctx.checkout, ["add", "-f", ".npmrc"])

      shown = overlaid(ctx)

      for rel <- Map.keys(secrets), do: assert(shown[rel] == {:file, ""}, rel)
      assert shown[".arbiter"] == {:dir, ""}
      refute Map.has_key?(shown, ".npmrc")

      # Hidden from the command only: the checkout keeps its files.
      for {rel, body} <- secrets, do: assert(File.read!(Path.join(ctx.checkout, rel)) == body)
    end

    test "mounts/3: the git config is shown with its credentials cut out", ctx do
      url = "https://user:planted-secret@example.invalid/r.git"
      OfflineFakes.git!(ctx.checkout, ["config", "remote.origin.url", url])
      OfflineFakes.git!(ctx.checkout, ["config", "http.extraheader", "AUTHORIZATION: planted"])

      assert {:file, config} = overlaid(ctx)[".git/config"]

      refute config =~ "planted"
      assert config =~ "url = https://redacted@example.invalid/r.git"
      assert File.read!(Path.join(ctx.checkout, ".git/config")) =~ "planted-secret"
    end

    test "mounts/3: a repo's seed paths are mounted writable", ctx do
      File.mkdir_p!(Path.join(ctx.checkout, "priv/plts"))
      workspace = %{config: %{"worker" => %{"seed_paths" => ["priv/plts", "../x", "missing"]}}}

      assert {:ok, %{exit_status: 0}} = container(ctx, "true", %{workspace: workspace})

      writable =
        for volume <- OfflineFakes.values(run_argv(ctx), "-v"),
            [source, target, "rw"] <- [String.split(volume, ":")],
            source == target and String.starts_with?(target, ctx.checkout <> "/"),
            do: Path.relative_to(target, ctx.checkout)

      assert writable == ["_build", "deps", "priv/plts"]
    end

    # What the container is shown in place of the checkout's own paths:
    # `%{relative path => {:file, content} | {:dir, listing}}`. The sources go
    # with the run, so the command itself reads them, from the recorded argv.
    # Each must be read-only and laid over the checkout's mount.
    defp overlaid(ctx) do
      script = ~S"""
      tr '\0' '\n' < "$ARGV_FILE" | awk 'volume {print} {volume = ($0 == "-v")}' |
      while IFS=: read -r source target mode; do
        [ "$source" != "$target" ] && [ "$mode" = ro ] || continue
        if [ -d "$source" ]; then
          printf 'dir\t%s\t%s\0' "$target" "$(ls -A "$source")"
        else
          printf 'file\t%s\t%s\0' "$target" "$(cat "$source")"
        fi
      done
      """

      argv_file = Path.join(ctx.bin, "run.argv")

      assert {:ok, %{exit_status: 0, output: output}} =
               container(ctx, "ARGV_FILE='#{argv_file}'\n" <> script)

      volumes = OfflineFakes.values(run_argv(ctx), "-v")
      tree = Enum.find_index(volumes, &(&1 == "#{ctx.checkout}:#{ctx.checkout}:ro"))

      for entry <- String.split(output, "\0", trim: true), into: %{} do
        [kind, target, content] = String.split(entry, "\t", parts: 3)
        assert Enum.find_index(volumes, &(&1 =~ ":#{target}:ro")) > tree

        {Path.relative_to(target, ctx.checkout), {String.to_existing_atom(kind), content}}
      end
    end
  end

  defp await_pid(file, tries) when tries > 0 do
    with {:ok, text} <- File.read(file),
         {pid, "\n"} <- Integer.parse(text) do
      pid
    else
      _ ->
        receive do
        after
          25 -> await_pid(file, tries - 1)
        end
    end
  end

  defp binds(argv, flag),
    do: for([^flag, src, dst] <- Enum.chunk_every(argv, 3, 1), src == dst, do: dst)

  defp binds(argv, flag, source),
    do: for([^flag, ^source, dst] <- Enum.chunk_every(argv, 3, 1), do: dst)

  defp index(argv, [flag, value]) do
    argv
    |> Enum.chunk_every(2, 1)
    |> Enum.find_index(&(&1 == [flag, value]))
  end
end
