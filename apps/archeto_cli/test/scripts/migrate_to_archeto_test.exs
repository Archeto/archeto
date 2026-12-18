defmodule ArchetoCli.Scripts.MigrateToArchetoTest do
  @moduledoc """
  `scripts/migrate-to-archeto.sh`: the install-footprint move (R5,
  `docs/migrate-to-archeto.md`) of a Wardmast install (`~/.wardmast`,
  `wardmast.service`, `wardmast.env`) to the Archeto names.

  Every test runs the real script against a throwaway `$HOME`, with stub
  `systemctl` and `launchctl` first on `PATH`, so nothing ever reaches the
  operator's real service managers. The stubs log each call to
  `$HOME/stub/systemctl.log` / `launchctl.log`; `systemctl is-active` answers
  from `stub/active-units`, `is-enabled` from `stub/enabled-units` (which
  `enable` / `disable` keep up to date), and `list-units` prints
  `stub/active-scopes` (one unit per line). `$HOME/stub` is not part of the
  install, so tree comparisons leave it out.
  """
  use ExUnit.Case, async: true

  alias ArchetoCli.Cmd.Doctor.DataHome

  @root Path.expand("../../../..", __DIR__)
  @script Path.join(@root, "scripts/migrate-to-archeto.sh")

  @cloak_lines [
    "WARDMAST_CLOAK_KEY=c2VjcmV0LWNsb2FrLWtleS0zMi1ieXRlcy1sb25nISE=",
    "WARDMAST_CLOAK_KEY_OLD=\"b2xkLWtleQ==\"",
    "ARBITER_CLOAK_KEY_GENERATION=2",
    "WARDMAST_CLOAK_KEY_REF=file:%HOME%/.wardmast/cloak.key"
  ]

  @old_env """
  # operator secrets
  SECRET_KEY_BASE=abc
  #{Enum.join(@cloak_lines, "\n")}
  WARDMAST_BIND_ADDRESS=0.0.0.0
  ARB_WORKER_MEMORY_MAX=8G
  WARDMAST_PRIMARY_CHECKOUT=%HOME%/dev/arbiter
  WARDMAST_DATA_HOME=%HOME%/.wardmast
  ARB_DATA_HOME=%HOME%/.wardmast
  DATABASE_PATH=%HOME%/.wardmast/arbiter.sqlite3
  WARDMAST_FIPS=0
  ARB_TOKEN=keep-me
  ARBITER_MCP_TOKEN=keep-me-too
  ARB_NODE_HOME=%HOME%/.arbiter-node
  PATH=/usr/bin:%HOME%/.wardmast/bin
  """

  # What `archeto install service` wrote for a release install before R5.
  @old_unit """
  [Unit]
  Description=Archeto stack (Postgres + Phoenix)
  Documentation=https://github.com/wardmast/wardmast

  [Service]
  Type=exec
  WorkingDirectory=%HOME%/.wardmast
  EnvironmentFile=-%HOME%/.wardmast/wardmast.env
  Environment=WARDMAST_DATA_HOME=%HOME%/.wardmast
  Environment=ARB_DATA_HOME=%HOME%/.wardmast
  StandardOutput=append:%HOME%/.wardmast/log/wardmast.log
  StandardError=append:%HOME%/.wardmast/log/wardmast.log
  ExecStart=%HOME%/.wardmast/current/bin/wardmast start
  Restart=on-failure
  RestartSec=10
  OOMPolicy=continue
  ManagedOOMPreference=avoid

  [Install]
  WantedBy=default.target
  """

  setup do
    home = Path.join(System.tmp_dir!(), "migrate-ar-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)
    on_exit(fn -> File.rm_rf!(home) end)

    bin = Path.join(home, "stub")
    File.mkdir_p!(bin)

    stub!(bin, "systemctl", """
    #!/bin/sh
    s="$HOME/stub"
    echo "$*" >> "$s/systemctl.log"
    last="$(printf '%s\\n' "$@" | tail -n 1)"
    case "$*" in
      *is-active*) grep -qx "$last" "$s/active-units" 2>/dev/null; exit $? ;;
      *is-enabled*) grep -qx "$last" "$s/enabled-units" 2>/dev/null; exit $? ;;
      *list-units*) cat "$s/active-scopes" 2>/dev/null; exit 0 ;;
    esac
    if [ -f "$s/fail-systemctl" ]; then exit 1; fi
    case "$*" in
      *" disable "*) grep -vx "$last" "$s/enabled-units" > "$s/e.tmp" 2>/dev/null; mv "$s/e.tmp" "$s/enabled-units" ;;
      *" enable "*) echo "$last" >> "$s/enabled-units" ;;
    esac
    exit 0
    """)

    stub!(bin, "launchctl", """
    #!/bin/sh
    echo "$*" >> "$HOME/stub/launchctl.log"
    case "$1" in
      list)
        grep -qx "$2" "$HOME/stub/running-agents" 2>/dev/null && { echo '{'; echo '	"PID" = 4242;'; echo '};'; exit 0; }
        grep -qx "$2" "$HOME/stub/loaded-agents" 2>/dev/null && { echo '{'; echo '};'; exit 0; }
        exit 113
        ;;
    esac
    exit 0
    """)

    runtime = Path.join(home, "run-user")
    File.mkdir_p!(runtime)
    {:ok, home: home, runtime: runtime}
  end

  defp stub!(bin, name, body) do
    path = Path.join(bin, name)
    File.write!(path, body)
    File.chmod!(path, 0o755)
  end

  defp run(home, args \\ []) do
    path = Path.join(home, "stub") <> ":" <> System.get_env("PATH")

    System.cmd("bash", [@script | args],
      env: [
        {"HOME", home},
        {"PATH", path},
        {"XDG_CONFIG_HOME", nil},
        {"XDG_CACHE_HOME", nil},
        {"XDG_RUNTIME_DIR", Path.join(home, "run-user")}
      ],
      stderr_to_stdout: true
    )
  end

  defp sub(text, home), do: String.replace(text, "%HOME%", home)

  defp units(home), do: Path.join(home, ".config/systemd/user")

  # A realistic Wardmast install as R4 left it: the data home (release, DB,
  # snapshots, env file, logs, cookie), a user unit with drop-ins and the
  # logrotate units, the recorded checkout (a dev checkout with its own env file
  # and launcher), provider logins under ~/.cache/arbiter, and the ~/.arbiter
  # symlink the first migration left behind.
  defp legacy_install!(home) do
    old = Path.join(home, ".wardmast")
    File.mkdir_p!(Path.join(old, "releases/v0.9.0/bin"))
    File.mkdir_p!(Path.join(old, "snapshots"))
    File.mkdir_p!(Path.join(old, "log"))
    File.write!(Path.join(old, "releases/v0.9.0/bin/archeto"), "#!/bin/sh\n")
    File.write!(Path.join([old, "releases/v0.9.0/bin", "wardmast"]), "#!/bin/sh\n")
    File.write!(Path.join(old, "arbiter.sqlite3"), "DB")
    File.write!(Path.join(old, "arbiter.sqlite3-wal"), "WAL")
    File.write!(Path.join(old, "release.cookie"), "cookie")
    File.write!(Path.join(old, "snapshots/arbiter-pre-v0.9.0-20261201T000000Z.sqlite3"), "SNAP")
    File.write!(Path.join(old, "log/wardmast.log"), "line\n")
    File.write!(Path.join(old, "log/wardmast.log.1.gz"), "old")
    # The previous (Arbiter -> Wardmast) migration's backup stays as it is.
    File.write!(Path.join(old, "wardmast.env.pre-migrate"), "ARBITER_CLOAK_KEY=old\n")

    File.write!(
      Path.join(old, "log/logrotate.conf"),
      sub("\"%HOME%/.wardmast/log/wardmast.log\" {\n    daily\n}\n", home)
    )

    env = Path.join(old, "wardmast.env")
    File.write!(env, sub(@old_env, home))
    File.chmod!(env, 0o600)
    File.ln_s!(Path.join(old, "releases/v0.9.0"), Path.join(old, "current"))
    File.ln_s!(".wardmast", Path.join(home, ".arbiter"))

    units = units(home)
    File.mkdir_p!(Path.join(units, "wardmast.service.d"))
    File.write!(Path.join(units, "wardmast.service"), sub(@old_unit, home))

    File.write!(
      Path.join(units, "wardmast.service.d/oom.conf"),
      "[Service]\nEnvironmentFile=-%h/.wardmast/wardmast.env\nOOMPolicy=continue\n"
    )

    File.write!(
      Path.join(units, "wardmast.service.d/worktree.conf"),
      "[Service]\nEnvironment=ARBITER_WORKTREE_ROOT=#{home}/wt\n"
    )

    File.write!(
      Path.join(units, "wardmast-logrotate.service"),
      sub(
        "[Unit]\nDescription=Rotate Archeto log file\n\n[Service]\nType=oneshot\n" <>
          "ExecStart=logrotate --state %HOME%/.wardmast/log/logrotate.state %HOME%/.wardmast/log/logrotate.conf\n",
        home
      )
    )

    File.write!(
      Path.join(units, "wardmast-logrotate.timer"),
      "[Timer]\nOnCalendar=daily\n[Install]\nWantedBy=timers.target\n"
    )

    File.write!(Path.join(home, "stub/enabled-units"), "wardmast.service\n")

    checkout = Path.join(home, "dev/arbiter")
    File.mkdir_p!(Path.join(checkout, "apps"))
    File.write!(Path.join(checkout, "mix.exs"), "")
    File.write!(Path.join(checkout, ".wardmast.env"), "WARDMAST_PORT=4848\nSECRET_KEY_BASE=dev\n")

    File.write!(
      Path.join(checkout, ".run-server.sh"),
      "#!/bin/sh\nset -e\nif [ -f .wardmast.env ]; then set -a; . ./.wardmast.env; set +a; fi\nexec mix phx.server\n"
    )

    File.mkdir_p!(Path.join(home, ".config/wardmast"))
    File.write!(Path.join(home, ".config/wardmast/home"), "#{checkout}\n")

    cache = Path.join(home, ".cache/arbiter")
    File.mkdir_p!(Path.join(cache, "worker-claude"))
    File.mkdir_p!(Path.join(cache, "worker-codex"))
    File.mkdir_p!(Path.join(cache, "scratch/worker-tmp/bd-x"))
    File.write!(Path.join(cache, "worker-claude/.credentials.json"), "{\"login\":1}")
    File.write!(Path.join(cache, "worker-codex/auth.json"), "{\"codex\":1}")
    File.write!(Path.join(cache, "scratch/worker-tmp/bd-x/f"), "scratch")
    :ok
  end

  # path => contents for every regular file, symlink and directory under `dir`,
  # for no-op and round-trip checks. A symlinked directory is recorded as a link
  # and not descended into (`Path.wildcard/2` would follow it). The stub logs
  # are not part of the install.
  defp tree(dir), do: dir |> walk() |> Map.new()

  defp walk(dir) do
    dir
    |> File.ls!()
    |> Enum.reject(&(&1 == "stub"))
    |> Enum.flat_map(fn name ->
      path = Path.join(dir, name)

      case File.lstat!(path) do
        %File.Stat{type: :symlink} -> [{path, {:link, File.read_link!(path)}}]
        %File.Stat{type: :directory} -> [{path, :dir} | walk(path)]
        _ -> [{path, {File.read!(path), mode(path)}}]
      end
    end)
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  defp calls(home, tool \\ "systemctl") do
    case File.read(Path.join([home, "stub", "#{tool}.log"])) do
      {:ok, body} -> body
      _ -> ""
    end
  end

  test "script exists and is executable" do
    assert %File.Stat{mode: mode} = File.stat!(@script)
    assert Bitwise.band(mode, 0o100) != 0
  end

  test "--help prints usage and exits 0", %{home: home} do
    {out, code} = run(home, ["--help"])
    assert code == 0
    assert out =~ "Usage: scripts/migrate-to-archeto.sh"
    assert out =~ "--rollback"
  end

  test "rejects unknown arguments", %{home: home} do
    {out, code} = run(home, ["--bogus"])
    assert code == 2
    assert out =~ "Usage"
  end

  describe "fresh run on a Wardmast install" do
    test "moves the data home, leaves ~/.wardmast as a symlink, keeps arbiter.sqlite3", %{
      home: home
    } do
      legacy_install!(home)
      {out, code} = run(home)
      assert code == 0, out

      new = Path.join(home, ".archeto")
      assert File.dir?(new)
      refute File.exists?(Path.join(home, ".archeto.migrating"))
      assert {:ok, ".archeto"} = File.read_link(Path.join(home, ".wardmast"))
      assert File.read!(Path.join(new, "arbiter.sqlite3")) == "DB"
      assert File.read!(Path.join(new, "arbiter.sqlite3-wal")) == "WAL"
      assert File.read!(Path.join(new, "release.cookie")) == "cookie"
      assert File.exists?(Path.join(new, "snapshots/arbiter-pre-v0.9.0-20261201T000000Z.sqlite3"))
      # The first migration's link still reaches the data home (through ~/.wardmast).
      assert File.read!(Path.join(home, ".arbiter/arbiter.sqlite3")) == "DB"
      # The single-instance lock and the old migration's backup keep their names.
      assert File.read!(Path.join(new, "wardmast.env.pre-migrate")) == "ARBITER_CLOAK_KEY=old\n"
    end

    test "repoints `current` and renames the logs", %{home: home} do
      legacy_install!(home)
      {_, 0} = run(home)

      new = Path.join(home, ".archeto")
      assert File.read_link!(Path.join(new, "current")) == Path.join(new, "releases/v0.9.0")
      assert File.read!(Path.join(new, "log/archeto.log")) == "line\n"
      assert File.read!(Path.join(new, "log/archeto.log.1.gz")) == "old"
      refute File.exists?(Path.join(new, "log/wardmast.log"))

      conf = File.read!(Path.join(new, "log/logrotate.conf"))
      assert conf =~ ~s("#{new}/log/archeto.log")
    end

    test "env file: archeto.env (0600), keys rewritten, .pre-migrate is the original", %{
      home: home
    } do
      legacy_install!(home)
      original = File.read!(Path.join(home, ".wardmast/wardmast.env"))
      {out, 0} = run(home)

      new = Path.join(home, ".archeto")
      env = Path.join(new, "archeto.env")
      refute File.exists?(Path.join(new, "wardmast.env"))
      body = File.read!(env)

      assert body =~ "\nARCHETO_BIND_ADDRESS=0.0.0.0\n"
      assert body =~ "\nARCHETO_WORKER_MEMORY_MAX=8G\n"
      assert body =~ "\nARCHETO_PRIMARY_CHECKOUT=#{home}/dev/arbiter\n"
      assert body =~ "\nARCHETO_DATA_HOME=#{new}\n"
      assert body =~ "\nDATABASE_PATH=#{new}/arbiter.sqlite3\n"
      assert body =~ "\nPATH=/usr/bin:#{new}/bin\n"
      refute body =~ "WARDMAST_BIND_ADDRESS"
      refute body =~ ~r/^(WARDMAST|ARB)_DATA_HOME=/m
      refute body =~ "ARB_WORKER_MEMORY_MAX"
      # Not on the rewrite list (read under its Wardmast name), the worker
      # contract and other installs' variables: untouched.
      assert body =~ "\nWARDMAST_FIPS=0\n"
      assert body =~ "\nARB_TOKEN=keep-me\n"
      assert body =~ "\nARBITER_MCP_TOKEN=keep-me-too\n"
      assert body =~ "\nARB_NODE_HOME=#{home}/.arbiter-node\n"
      assert body =~ "\nSECRET_KEY_BASE=abc\n"

      assert mode(env) == 0o600
      assert File.read!(env <> ".pre-migrate") == original
      assert mode(env <> ".pre-migrate") == 0o600
      assert out =~ "archeto.env.pre-migrate"
    end

    test "never touches a *_CLOAK_KEY* line, name or value", %{home: home} do
      legacy_install!(home)
      {out, 0} = run(home)

      lines = home |> Path.join(".archeto/archeto.env") |> File.read!() |> String.split("\n")

      for line <- @cloak_lines do
        assert sub(line, home) in lines, "cloak line changed or lost: #{line}"
      end

      refute Enum.any?(lines, &String.starts_with?(&1, "ARCHETO_CLOAK"))
      # A cloak ref naming the old home still resolves through ~/.wardmast; say so.
      assert out =~ "WARDMAST_CLOAK_KEY_REF"
    end

    test "installs archeto.service from the old unit and parks the old files as *.pre-archeto",
         %{home: home} do
      legacy_install!(home)
      {out, 0} = run(home)

      units = units(home)
      new = Path.join(home, ".archeto")
      unit = File.read!(Path.join(units, "archeto.service"))

      assert unit =~ "WorkingDirectory=#{new}\n"
      assert unit =~ "EnvironmentFile=-#{new}/archeto.env\n"
      assert unit =~ "Environment=ARCHETO_DATA_HOME=#{new}\n"
      assert unit =~ "StandardOutput=append:#{new}/log/archeto.log\n"
      assert unit =~ "ExecStart=#{new}/current/bin/archeto start\n"
      assert unit =~ "OOMPolicy=continue\n"
      refute unit =~ "ARB_DATA_HOME"
      refute unit =~ "WARDMAST_DATA_HOME"
      # (the repo URL in Documentation= is not a footprint name)
      stripped =
        unit
        |> String.replace(home, "~")
        |> String.split("\n")
        |> Enum.reject(&String.starts_with?(&1, "Documentation="))
        |> Enum.join("\n")

      refute stripped =~ ~r/wardmast/i

      oom = File.read!(Path.join(units, "archeto.service.d/oom.conf"))
      assert oom =~ "EnvironmentFile=-%h/.archeto/archeto.env\n"
      wt = File.read!(Path.join(units, "archeto.service.d/worktree.conf"))
      assert wt =~ "Environment=ARCHETO_WORKTREE_ROOT=#{home}/wt\n"

      rot = File.read!(Path.join(units, "archeto-logrotate.service"))
      assert rot =~ "#{new}/log/logrotate.conf"
      assert File.exists?(Path.join(units, "archeto-logrotate.timer"))

      for old <-
            ~w(wardmast.service wardmast.service.d wardmast-logrotate.service wardmast-logrotate.timer) do
        refute File.exists?(Path.join(units, old)), "#{old} is still in the unit search path"
        assert File.exists?(Path.join(units, old <> ".pre-archeto")), "#{old} was not parked"
      end

      calls = calls(home)
      assert calls =~ "--user disable wardmast.service"
      assert calls =~ "--user disable --now wardmast-logrotate.timer"
      assert calls =~ "--user daemon-reload"
      assert calls =~ "--user enable archeto.service"
      assert calls =~ "--user enable --now archeto-logrotate.timer"
      # It prepares the unit; the operator starts it after reading the notes.
      refute calls =~ "start archeto.service"
      refute calls =~ "restart"
      assert out =~ "systemctl --user start archeto.service"
      assert out =~ "archeto doctor"
    end

    test "rewrites %h paths of the unit `install service` generates", %{home: home} do
      legacy_install!(home)

      File.write!(Path.join(units(home), "wardmast.service"), """
      [Unit]
      Description=Wardmast stack
      [Service]
      WorkingDirectory=%h/.wardmast
      EnvironmentFile=-%h/.wardmast/wardmast.env
      ExecStart=%h/.wardmast/current/bin/wardmast start
      [Install]
      WantedBy=default.target
      """)

      {out, 0} = run(home)
      unit = File.read!(Path.join(units(home), "archeto.service"))
      assert unit =~ "Description=Archeto stack\n", out
      assert unit =~ "WorkingDirectory=%h/.archeto\n"
      assert unit =~ "EnvironmentFile=-%h/.archeto/archeto.env\n"
      assert unit =~ "ExecStart=%h/.archeto/current/bin/archeto start\n"
    end

    test "stops before switching units when a migrated EnvironmentFile= names a missing file; " <>
           "a re-run finishes the switch",
         %{home: home} do
      legacy_install!(home)

      File.write!(
        Path.join(units(home), "wardmast.service.d/extra.conf"),
        "[Service]\nEnvironmentFile=-%h/.wardmast/missing.env\n"
      )

      {out, code} = run(home)
      refute code == 0
      assert out =~ "EnvironmentFile"
      assert out =~ "missing.env"

      # Nothing switched yet: the old unit is in place and still enabled.
      units = units(home)
      assert File.exists?(Path.join(units, "wardmast.service"))
      refute File.exists?(Path.join(units, "wardmast.service.pre-archeto"))
      refute calls(home) =~ "disable"
      assert File.read!(Path.join(home, "stub/enabled-units")) =~ "wardmast.service"

      File.write!(Path.join(home, ".archeto/missing.env"), "")
      {out, 0} = run(home)

      refute File.exists?(Path.join(units, "wardmast.service")), out
      assert File.exists?(Path.join(units, "wardmast.service.pre-archeto"))
      calls = calls(home)
      assert calls =~ "--user disable wardmast.service"
      assert calls =~ "--user daemon-reload"
      assert calls =~ "--user enable archeto.service"
      assert out =~ "systemctl --user start archeto.service"
    end

    test "a systemctl that rejects daemon-reload/enable does not abort the migration", %{
      home: home
    } do
      legacy_install!(home)
      File.write!(Path.join(home, "stub/fail-systemctl"), "")

      {out, 0} = run(home)
      assert File.exists?(Path.join(units(home), "archeto.service"))
      assert File.exists?(Path.join(home, ".archeto/archeto.env"))
      assert out =~ "run these yourself"
      assert out =~ "systemctl --user daemon-reload"
    end

    test "moves the recorded checkout and the checkout's own env file", %{home: home} do
      legacy_install!(home)
      {_, 0} = run(home)

      checkout = Path.join(home, "dev/arbiter")
      assert File.read!(Path.join(home, ".config/archeto/home")) == "#{checkout}\n"
      assert {:ok, "archeto"} = File.read_link(Path.join(home, ".config/wardmast"))

      assert File.read!(Path.join(checkout, ".archeto.env")) =~ "ARCHETO_PORT=4848\n"
      refute File.exists?(Path.join(checkout, ".wardmast.env"))
      launcher = File.read!(Path.join(checkout, ".run-server.sh"))
      assert launcher =~ ". ./.archeto.env"
      refute launcher =~ ".wardmast.env"
    end

    test "leaves a launcher an R5 `install service` wrote (it already sources .archeto.env)",
         %{home: home} do
      legacy_install!(home)
      checkout = Path.join(home, "dev/arbiter")
      launcher = Path.join(checkout, ".run-server.sh")

      # ArchetoCli.Cmd.InstallService.Unit's launcher, as R5 writes it.
      body = """
      #!/bin/sh
      set -e
      cd "$(dirname "$0")"
      for env_file in .archeto.env .wardmast.env; do
        if [ -f "$env_file" ]; then
          set -a
          . "./$env_file"
          set +a
          break
        fi
      done
      exec mix phx.server
      """

      File.write!(launcher, body)
      {_, 0} = run(home)

      assert File.read!(launcher) == body
      refute File.exists?(launcher <> ".pre-archeto")
    end

    test "moves the worker login dirs to ~/.cache/archeto and leaves links; scratch stays", %{
      home: home
    } do
      legacy_install!(home)
      {_, 0} = run(home)

      cache = Path.join(home, ".cache")

      for {dir, file, body} <- [
            {"worker-claude", ".credentials.json", "{\"login\":1}"},
            {"worker-codex", "auth.json", "{\"codex\":1}"}
          ] do
        assert File.read!(Path.join([cache, "archeto", dir, file])) == body
        assert {:ok, "../archeto/" <> ^dir} = File.read_link(Path.join([cache, "arbiter", dir]))
      end

      # A live run's sandbox is not ours to move.
      assert File.read!(Path.join(cache, "arbiter/scratch/worker-tmp/bd-x/f")) == "scratch"
      refute File.exists?(Path.join(cache, "archeto/scratch"))
    end

    test "leaves the worker login dirs alone while a worker scope is active", %{home: home} do
      legacy_install!(home)
      File.write!(Path.join(home, "stub/active-scopes"), "arb-run-i1a2b3c4d-bd-x-00ff.scope\n")

      {out, 0} = run(home)
      assert File.dir?(Path.join(home, ".cache/arbiter/worker-claude"))
      refute File.exists?(Path.join(home, ".cache/archeto/worker-claude"))
      assert out =~ "worker"
      # The rest of the migration went ahead.
      assert File.exists?(Path.join(units(home), "archeto.service"))
    end

    test "keeps a live session's dead-man switch fed across the data-home move", %{
      home: home,
      runtime: runtime
    } do
      legacy_install!(home)
      sockets = Path.join(runtime, "arbiter")
      File.mkdir_p!(sockets)
      old_hb = Path.join(sockets, heartbeat_name(Path.join(home, ".wardmast")))
      File.write!(old_hb, "t0")

      {_, 0} = run(home)

      new_hb = Path.join(sockets, heartbeat_name(Path.join(home, ".archeto")))
      assert File.stat!(new_hb).inode == File.stat!(old_hb).inode
    end

    test "--dry-run changes nothing", %{home: home} do
      legacy_install!(home)
      before = tree(home)
      {out, code} = run(home, ["--dry-run"])
      assert code == 0, out
      assert tree(home) == before
      assert out =~ "dry run"
      assert out =~ "would move #{home}/.wardmast"
    end
  end

  # `Archeto.Sessions.Naming`'s heartbeat file name for a data home.
  defp heartbeat_name(data_home) do
    "heartbeat-" <>
      (:crypto.hash(:sha256, data_home) |> Base.encode16(case: :lower) |> binary_part(0, 12))
  end

  describe "LaunchAgent (macOS)" do
    defp launch_agent!(home) do
      agents = Path.join(home, "Library/LaunchAgents")
      File.mkdir_p!(agents)
      old = Path.join(home, ".wardmast")
      log = "#{old}/log/wardmast.log"

      File.write!(Path.join(agents, "com.wardmast.server.plist"), """
      <?xml version="1.0" encoding="UTF-8"?>
      <plist version="1.0">
      <dict>
        <key>Label</key>
        <string>com.wardmast.server</string>
        <key>ProgramArguments</key>
        <array>
          <string>/bin/sh</string>
          <string>#{old}/launchd-run.sh</string>
        </array>
        <key>WorkingDirectory</key>
        <string>#{old}</string>
        <key>EnvironmentVariables</key>
        <dict>
          <key>PATH</key>
          <string>/usr/bin:/bin</string>
          <key>WARDMAST_DATA_HOME</key>
          <string>#{old}</string>
          <key>ARB_DATA_HOME</key>
          <string>#{old}</string>
          <key>WARDMAST_SERVER_LOG</key>
          <string>#{log}</string>
        </dict>
        <key>StandardOutPath</key>
        <string>#{log}</string>
        <key>StandardErrorPath</key>
        <string>#{log}</string>
      </dict>
      </plist>
      """)

      File.write!(Path.join(old, "launchd-run.sh"), """
      #!/bin/sh
      set -e
      env_file='#{old}/wardmast.env'
      cd '#{old}'
      exec '#{old}/current/bin/wardmast' start
      """)

      File.write!(Path.join(home, "stub/loaded-agents"), "com.wardmast.server\n")
    end

    test "writes com.archeto.server from the old plist; the log env and the log agree (#1603)",
         %{home: home} do
      legacy_install!(home)
      launch_agent!(home)

      {out, 0} = run(home)
      agents = Path.join(home, "Library/LaunchAgents")
      new = Path.join(home, ".archeto")
      plist = File.read!(Path.join(agents, "com.archeto.server.plist"))

      assert plist =~ "<string>com.archeto.server</string>"
      assert plist =~ "<string>#{new}/launchd-run.sh</string>"
      assert plist =~ "<key>ARCHETO_DATA_HOME</key>\n    <string>#{new}</string>"
      refute plist =~ "ARB_DATA_HOME"
      log = "#{new}/log/archeto.log"
      assert plist =~ "<key>ARCHETO_SERVER_LOG</key>\n    <string>#{log}</string>"
      assert plist =~ "<key>StandardOutPath</key>\n  <string>#{log}</string>"
      assert log == Archeto.Footprint.server_log(new)

      wrapper = File.read!(Path.join(new, "launchd-run.sh"))
      assert wrapper =~ "env_file='#{new}/archeto.env'"
      assert wrapper =~ "exec '#{new}/current/bin/archeto' start"

      refute File.exists?(Path.join(agents, "com.wardmast.server.plist"))
      assert File.exists?(Path.join(agents, "com.wardmast.server.plist.pre-archeto"))
      assert calls(home, "launchctl") =~ "bootout gui/"
      assert out =~ "launchctl bootstrap gui/"
    end

    test "refuses while the LaunchAgent runs", %{home: home} do
      legacy_install!(home)
      launch_agent!(home)
      File.write!(Path.join(home, "stub/running-agents"), "com.wardmast.server\n")
      before = tree(home)

      {out, code} = run(home)
      assert code == 1
      assert out =~ "com.wardmast.server"
      assert tree(home) == before
    end
  end

  describe "re-run" do
    test "is a no-op once migrated", %{home: home} do
      legacy_install!(home)
      {_, 0} = run(home)
      after_first = tree(home)
      File.rm!(Path.join(home, "stub/systemctl.log"))

      {out, code} = run(home)
      assert code == 0, out
      assert out =~ "already migrated"
      assert tree(home) == after_first

      calls = calls(home)
      refute calls =~ "disable"
      refute calls =~ "daemon-reload"
      refute calls =~ " enable "
    end

    test "on a host with no Wardmast install is a clean no-op", %{home: home} do
      {out, code} = run(home)
      assert code == 0, out
      assert out =~ "nothing to migrate"
      refute File.exists?(Path.join(home, ".archeto"))
      refute File.exists?(Path.join(home, ".config/systemd"))
    end

    test "finishes a half-done migration (data moved, unit not yet)", %{home: home} do
      legacy_install!(home)
      File.rename!(Path.join(home, ".wardmast"), Path.join(home, ".archeto"))
      File.ln_s!(".archeto", Path.join(home, ".wardmast"))

      {out, 0} = run(home)
      assert File.exists?(Path.join(units(home), "archeto.service")), out
      assert File.exists?(Path.join(home, ".archeto/archeto.env"))
      assert File.read_link!(Path.join(home, ".archeto/current")) =~ "/.archeto/releases/v0.9.0"
    end
  end

  describe "refusals (nothing touched)" do
    test "while wardmast.service is active", %{home: home} do
      legacy_install!(home)
      File.write!(Path.join(home, "stub/active-units"), "wardmast.service\n")
      before = tree(home)

      {out, code} = run(home)
      assert code == 1
      assert out =~ "wardmast.service is active"
      assert out =~ "systemctl --user stop wardmast.service"
      assert tree(home) == before
    end

    test "while archeto.service is active", %{home: home} do
      legacy_install!(home)
      File.write!(Path.join(home, "stub/active-units"), "archeto.service\n")
      before = tree(home)

      {out, code} = run(home)
      assert code == 1
      assert out =~ "archeto.service is active"
      assert tree(home) == before
    end

    test "while the pid file names a live server", %{home: home} do
      legacy_install!(home)
      File.write!(Path.join(home, ".wardmast/wardmast.pid"), System.pid())
      before = tree(home)

      {out, code} = run(home)
      assert code == 1
      assert out =~ "live server"
      assert tree(home) == before
    end

    test "when both ~/.wardmast and ~/.archeto are real directories", %{home: home} do
      legacy_install!(home)
      File.mkdir_p!(Path.join(home, ".archeto"))
      before = tree(home)

      {out, code} = run(home)
      assert code == 1
      assert out =~ "both"
      assert tree(home) == before
    end

    test "when ~/.arbiter is still a real directory (the first migration never ran)", %{
      home: home
    } do
      File.mkdir_p!(Path.join(home, ".arbiter"))
      File.write!(Path.join(home, ".arbiter/arbiter.sqlite3"), "DB")
      before = tree(home)

      {out, code} = run(home)
      assert code == 1
      assert out =~ "migrate-from-arbiter.sh"
      assert tree(home) == before
    end

    test "when the recorded checkout holds both .wardmast.env and .archeto.env", %{home: home} do
      legacy_install!(home)
      File.write!(Path.join(home, "dev/arbiter/.archeto.env"), "ARCHETO_PORT=4950\n")
      before = tree(home)

      {out, code} = run(home)
      assert code == 1
      assert out =~ "both"
      assert out =~ "dev/arbiter/.archeto.env"
      assert tree(home) == before
    end

    test "--dry-run and --rollback refuse too", %{home: home} do
      legacy_install!(home)
      File.write!(Path.join(home, "stub/active-units"), "wardmast.service\n")
      {_, code} = run(home, ["--dry-run"])
      assert code == 1
      {_, code} = run(home, ["--rollback"])
      assert code == 1
    end
  end

  describe "--rollback" do
    test "restores the Wardmast footprint exactly; the Archeto files are parked", %{home: home} do
      legacy_install!(home)
      before = tree(home)
      {_, 0} = run(home)
      File.rm!(Path.join(home, "stub/systemctl.log"))

      {out, code} = run(home, ["--rollback"])
      assert code == 0, out

      now = tree(home)
      parked = now |> Map.keys() |> Enum.filter(&String.contains?(&1, ".rolled-back"))

      # Every original path is back, byte for byte (and mode), links included.
      assert Map.drop(now, parked) == before

      assert Enum.sort(Enum.map(parked, &Path.relative_to(&1, home))) ==
               Enum.sort([
                 ".config/systemd/user/archeto-logrotate.service.rolled-back",
                 ".config/systemd/user/archeto-logrotate.timer.rolled-back",
                 ".config/systemd/user/archeto.service.d.rolled-back",
                 ".config/systemd/user/archeto.service.d.rolled-back/oom.conf",
                 ".config/systemd/user/archeto.service.d.rolled-back/worktree.conf",
                 ".config/systemd/user/archeto.service.rolled-back",
                 ".wardmast/archeto.env.rolled-back",
                 "dev/arbiter/.archeto.env.rolled-back"
               ])

      calls = calls(home)
      assert calls =~ "--user disable archeto.service"
      assert calls =~ "--user daemon-reload"
      assert calls =~ "--user enable wardmast.service"
      assert out =~ "systemctl --user start wardmast.service"
    end

    test "is a no-op on a host that was never migrated, and a second rollback is too", %{
      home: home
    } do
      legacy_install!(home)
      before = tree(home)
      {out, 0} = run(home, ["--rollback"])
      assert out =~ "nothing to roll back"
      assert tree(home) == before

      {_, 0} = run(home)
      {_, 0} = run(home, ["--rollback"])
      after_rollback = tree(home)
      {out, 0} = run(home, ["--rollback"])
      assert out =~ "nothing to roll back"
      assert tree(home) == after_rollback
    end

    test "migrate -> rollback -> migrate ends where one migration does", %{home: home} do
      legacy_install!(home)
      {_, 0} = run(home)
      once = tree(home) |> Map.drop(Enum.filter(Map.keys(tree(home)), &(&1 =~ "rolled-back")))

      {_, 0} = run(home, ["--rollback"])
      {out, 0} = run(home)
      again = tree(home)
      again = Map.drop(again, Enum.filter(Map.keys(again), &(&1 =~ "rolled-back")))

      assert again == once, out
    end

    test "--rollback --dry-run changes nothing", %{home: home} do
      legacy_install!(home)
      {_, 0} = run(home)
      migrated = tree(home)
      {out, 0} = run(home, ["--rollback", "--dry-run"])
      assert out =~ "would move #{home}/.archeto"
      assert tree(home) == migrated
    end
  end

  describe "server, CLI and the installed unit agree on the data home (#1640 class)" do
    # The environment systemd hands the server: the unit's (and drop-ins')
    # single-assignment `Environment=` lines in order, then each
    # `EnvironmentFile=` on top (systemd lets the files win).
    defp service_env(home, unit_name) do
      dir = units(home)

      files =
        [Path.join(dir, unit_name)] ++
          (Path.join([dir, unit_name <> ".d", "*.conf"]) |> Path.wildcard() |> Enum.sort())

      lines = Enum.flat_map(files, &(&1 |> File.read!() |> String.split("\n")))

      inline =
        for "Environment=" <> pair <- lines, reduce: %{} do
          acc ->
            [k, v] = pair |> String.trim("\"") |> String.split("=", parts: 2)
            Map.put(acc, k, v)
        end

      for "EnvironmentFile=" <> file <- lines, reduce: inline do
        acc ->
          path = file |> String.trim_leading("-") |> String.replace("%h", home)

          case File.read(path) do
            {:ok, body} -> Map.merge(acc, parse_env(body))
            _ -> acc
          end
      end
    end

    defp parse_env(body) do
      for line <- String.split(body, "\n"),
          [_, k, v] <- [Regex.run(~r/^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$/, line)],
          into: %{},
          do: {k, String.trim(v, "\"")}
    end

    # `rel/env.sh.eex`'s data-home block, run under `env` with HOME = `home`.
    defp shell_data_home(env, home) do
      block =
        @root
        |> Path.join("rel/env.sh.eex")
        |> File.read!()
        |> String.split("\n")
        |> Enum.drop_while(&(not String.contains?(&1, "data-home:begin")))
        |> Enum.take_while(&(not String.contains?(&1, "data-home:end")))
        |> Enum.join("\n")

      vars = ~w(ARCHETO_DATA_HOME WARDMAST_DATA_HOME ARB_DATA_HOME ARBITER_DATA_HOME)
      cmd_env = [{"HOME", home} | Enum.map(vars, &{&1, env[&1]})]

      {out, 0} =
        System.cmd("sh", ["-c", block <> "\nprintf %s \"$arbiter_data_home\""], env: cmd_env)

      out
    end

    defp views(home, unit_name) do
      server_env = service_env(home, unit_name)

      %{
        server: Archeto.Env.data_home_from(server_env, home),
        start_script: shell_data_home(server_env, home),
        cli: Archeto.Env.data_home_from(%{}, home),
        database: server_env["DATABASE_PATH"]
      }
    end

    test "before the migration everything names ~/.wardmast", %{home: home} do
      legacy_install!(home)
      old = Path.join(home, ".wardmast")
      v = views(home, "wardmast.service")
      assert {v.server, v.start_script, v.cli} == {old, old, old}
    end

    test "after it, the unit's pin, the server, the start script and the CLI all name ~/.archeto",
         %{home: home} do
      legacy_install!(home)
      {out, 0} = run(home)

      new = Path.join(home, ".archeto")
      unit = Path.join(units(home), "archeto.service")
      v = views(home, "archeto.service")

      assert v.server == new, out
      assert v.start_script == new
      assert v.cli == new
      assert v.database == Path.join(new, "arbiter.sqlite3")

      # The doctor's own split-brain check, over the installed unit.
      result =
        DataHome.check(
          cli_home: v.cli,
          unit_file: unit,
          server: %{"data_home" => v.server, "database_path" => v.database},
          current_target: Path.join(new, "releases/v0.9.0")
        )

      assert result.status == :ok, inspect(result)

      # #1603: what the unit appends to is what logrotate and the server's
      # LogRotator default watch.
      log = Archeto.Footprint.server_log(new)
      assert File.read!(unit) =~ "StandardOutput=append:#{log}\n"
      assert File.read!(Path.join(new, "log/logrotate.conf")) =~ ~s("#{log}")
    end

    test "after a rollback they all name ~/.wardmast again", %{home: home} do
      legacy_install!(home)
      {_, 0} = run(home)
      {_, 0} = run(home, ["--rollback"])

      old = Path.join(home, ".wardmast")
      v = views(home, "wardmast.service")
      assert {v.server, v.start_script, v.cli} == {old, old, old}
    end
  end

  describe "key renames: the service's files and the checkout's are planned apart" do
    # Archeto.Env logs a deprecation for the ARB_ spellings these tests read.
    @describetag capture_log: true

    # PORT as each reader resolves it (Archeto.Env's chain): a release unit (the
    # unit and the env files it loads), a dev-checkout unit (that, with the
    # checkout's env file sourced on top by .run-server.sh) and a checkout run
    # on its own (`arb start`, .run-server.sh).
    defp port_views(home, unit_name, checkout_env) do
      service = service_env(home, unit_name)
      checkout = checkout_env |> File.read!() |> parse_env()

      %{
        release_unit: Archeto.Env.get_from(service, "WARDMAST_PORT"),
        dev_unit: Archeto.Env.get_from(Map.merge(service, checkout), "WARDMAST_PORT"),
        checkout_run: Archeto.Env.get_from(checkout, "WARDMAST_PORT")
      }
    end

    for {svc, co, renamed?} <- [
          {"WARDMAST_PORT=4848", "ARB_PORT=4949", false},
          {"ARB_PORT=4848", "WARDMAST_PORT=4949", false},
          {"WARDMAST_PORT=4848", "WARDMAST_PORT=4949", true}
        ] do
      @svc svc
      @co co
      @renamed renamed?

      test "service #{svc}, checkout #{co}: every reader keeps its value", %{home: home} do
        legacy_install!(home)
        env = Path.join(home, ".wardmast/wardmast.env")
        File.write!(env, File.read!(env) <> @svc <> "\n")
        checkout = Path.join(home, "dev/arbiter")
        File.write!(Path.join(checkout, ".wardmast.env"), @co <> "\nSECRET_KEY_BASE=dev\n")
        before = port_views(home, "wardmast.service", Path.join(checkout, ".wardmast.env"))

        {out, 0} = run(home)

        after_views = port_views(home, "archeto.service", Path.join(checkout, ".archeto.env"))
        assert after_views == before, out

        service_file = File.read!(Path.join(home, ".archeto/archeto.env"))
        checkout_file = File.read!(Path.join(checkout, ".archeto.env"))
        # The service's other keys are renamed either way.
        assert service_file =~ "\nARCHETO_BIND_ADDRESS=0.0.0.0\n"

        if @renamed do
          assert service_file =~ "\nARCHETO_PORT=4848\n"
          assert checkout_file == "ARCHETO_PORT=4949\nSECRET_KEY_BASE=dev\n"
          refute out =~ "left these keys"
        else
          # Spelled differently: left under its names in both files, and said so.
          assert service_file =~ "\n#{@svc}\n"
          assert checkout_file == @co <> "\nSECRET_KEY_BASE=dev\n"
          refute service_file =~ "ARCHETO_PORT"
          assert out =~ ~r/spelled differently[^\n]*: [^\n]*\bPORT\b/

          # A re-run leaves it so.
          migrated = tree(home)
          {_, 0} = run(home)
          assert tree(home) == migrated
        end
      end
    end

    test "a key the service's own plan leaves alone keeps its names in the checkout too", %{
      home: home
    } do
      legacy_install!(home)

      # A multi-assignment line: the service's plan skips PORT. Renaming the
      # checkout's ARB_PORT would outrank this WARDMAST_PORT under a dev unit.
      File.write!(
        Path.join(units(home), "wardmast.service.d/port.conf"),
        ~s([Service]\nEnvironment="WARDMAST_PORT=5000" "WARDMAST_HOST=h"\n)
      )

      checkout = Path.join(home, "dev/arbiter")
      File.write!(Path.join(checkout, ".wardmast.env"), "ARB_PORT=4848\nSECRET_KEY_BASE=dev\n")

      {out, 0} = run(home)

      assert File.read!(Path.join(checkout, ".archeto.env")) ==
               "ARB_PORT=4848\nSECRET_KEY_BASE=dev\n"

      assert File.read!(Path.join(units(home), "archeto.service.d/port.conf")) =~
               ~s(Environment="WARDMAST_PORT=5000" "WARDMAST_HOST=h"\n)

      assert out =~ ~r/multi-assignment[^\n]*: [^\n]*\bPORT\b/
    end

    test "a data-home env file the unit does not load does not decide the unit's keys", %{
      home: home
    } do
      # The unit pins a home elsewhere; ~/.wardmast is a leftover it never reads.
      srv = Path.join(home, "srv")
      File.mkdir_p!(srv)
      File.write!(Path.join(srv, "wardmast.env"), "SECRET_KEY_BASE=x\n")
      File.mkdir_p!(Path.join(home, ".wardmast"))

      File.write!(
        Path.join(home, ".wardmast/wardmast.env"),
        "WARDMAST_PORT=1\nWARDMAST_BIND_ADDRESS=0.0.0.0\n"
      )

      File.mkdir_p!(units(home))

      File.write!(Path.join(units(home), "wardmast.service"), """
      [Service]
      EnvironmentFile=-#{srv}/wardmast.env
      Environment=WARDMAST_DATA_HOME=#{srv}
      Environment=ARB_PORT=2
      ExecStart=#{srv}/current/bin/wardmast start
      """)

      port = &Archeto.Env.get_from(service_env(home, &1), "WARDMAST_PORT")
      assert port.("wardmast.service") == "2"

      {out, 0} = run(home)

      assert port.("archeto.service") == "2", out
      assert File.read!(Path.join(units(home), "archeto.service")) =~ "Environment=ARB_PORT=2\n"

      assert File.read!(Path.join(home, ".archeto/archeto.env")) ==
               "WARDMAST_PORT=1\nARCHETO_BIND_ADDRESS=0.0.0.0\n"

      assert out =~ ~r/spelled differently[^\n]*: [^\n]*\bPORT\b/
    end

    test "a key also set in an EnvironmentFile= outside the data home keeps its names", %{
      home: home
    } do
      legacy_install!(home)
      # The data home's env file has ARB_WORKER_MEMORY_MAX=8G; this file, loaded
      # by the same unit but not rewritten, outranks it with WARDMAST_.
      extra = Path.join(home, "elsewhere/extra.env")
      File.mkdir_p!(Path.dirname(extra))
      File.write!(extra, "WARDMAST_WORKER_MEMORY_MAX=4G\n")

      File.write!(
        Path.join(units(home), "wardmast.service.d/extra.conf"),
        "[Service]\nEnvironmentFile=-#{extra}\n"
      )

      memory = &Archeto.Env.get_from(service_env(home, &1), "WARDMAST_WORKER_MEMORY_MAX")
      assert memory.("wardmast.service") == "4G"

      {out, 0} = run(home)

      assert memory.("archeto.service") == "4G", out
      assert File.read!(extra) == "WARDMAST_WORKER_MEMORY_MAX=4G\n"

      assert File.read!(Path.join(units(home), "archeto.service.d/extra.conf")) =~
               "EnvironmentFile=-#{extra}\n"

      body = File.read!(Path.join(home, ".archeto/archeto.env"))
      assert body =~ "\nARB_WORKER_MEMORY_MAX=8G\n"
      refute body =~ "ARCHETO_WORKER_MEMORY_MAX"
      assert body =~ "\nARCHETO_BIND_ADDRESS=0.0.0.0\n"
      assert out =~ ~r/does not rewrite: [^\n]*\bWORKER_MEMORY_MAX\b/
    end
  end

  describe "a data home pinned outside ~/.wardmast" do
    test "stays where it is: the unit keeps naming its wardmast.env, and unit, server and CLI " <>
           "agree on it; a rollback restores the unit",
         %{home: home} do
      ext = Path.join(home, "srv/data")
      File.mkdir_p!(Path.join(ext, "releases/v1/bin"))
      File.mkdir_p!(Path.join(ext, "log"))
      File.write!(Path.join(ext, "releases/v1/bin/archeto"), "#!/bin/sh\n")
      File.write!(Path.join([ext, "releases/v1/bin", "wardmast"]), "#!/bin/sh\n")
      File.ln_s!(Path.join(ext, "releases/v1"), Path.join(ext, "current"))
      File.write!(Path.join(ext, "log/wardmast.log"), "line\n")

      File.write!(
        Path.join(ext, "wardmast.env"),
        "SECRET_KEY_BASE=abc\nWARDMAST_CLOAK_KEY=c2VjcmV0\nWARDMAST_BIND_ADDRESS=0.0.0.0\n"
      )

      before = tree(ext)

      old_unit = """
      [Unit]
      Description=Wardmast stack
      [Service]
      WorkingDirectory=#{ext}
      EnvironmentFile=-#{ext}/wardmast.env
      Environment=WARDMAST_DATA_HOME=#{ext}
      Environment=ARB_DATA_HOME=#{ext}
      StandardOutput=append:#{ext}/log/wardmast.log
      ExecStart=#{ext}/current/bin/wardmast start
      [Install]
      WantedBy=default.target
      """

      File.mkdir_p!(units(home))
      File.write!(Path.join(units(home), "wardmast.service"), old_unit)
      File.write!(Path.join(home, "stub/enabled-units"), "wardmast.service\n")

      {out, 0} = run(home)

      # Not moved, nothing in it renamed or rewritten.
      assert tree(ext) == before, out
      refute File.exists?(Path.join(home, ".archeto"))
      refute File.exists?(Path.join(home, ".wardmast"))

      unit_file = Path.join(units(home), "archeto.service")
      unit = File.read!(unit_file)
      assert unit =~ "EnvironmentFile=-#{ext}/wardmast.env\n"
      assert unit =~ "Environment=ARCHETO_DATA_HOME=#{ext}\n"
      assert unit =~ "StandardOutput=append:#{ext}/log/wardmast.log\n"
      assert unit =~ "ExecStart=#{ext}/current/bin/archeto start\n"
      assert File.exists?(Path.join(units(home), "wardmast.service.pre-archeto"))
      assert calls(home) =~ "--user enable archeto.service"

      # The R5 CLI and server resolve the same files in that home (#1603).
      assert Archeto.Footprint.env_file(ext) == Path.join(ext, "wardmast.env")
      assert Archeto.Footprint.server_log(ext) == Path.join(ext, "log/wardmast.log")

      # #1640: the unit's pin, the server and a CLI whose shell pins that home agree.
      server = Archeto.Env.data_home_from(service_env(home, "archeto.service"), home)
      assert server == ext

      result =
        DataHome.check(
          cli_home: Archeto.Env.data_home_from(%{"WARDMAST_DATA_HOME" => ext}, home),
          unit_file: unit_file,
          server: %{"data_home" => server},
          current_target: Path.join(ext, "releases/v1")
        )

      assert result.status == :ok, inspect(result)

      {out, 0} = run(home, ["--rollback"])
      assert File.read!(Path.join(units(home), "wardmast.service")) == old_unit, out
      assert tree(ext) == before
      assert calls(home) =~ "--user enable wardmast.service"
    end
  end

  # The script renames `WARDMAST_<K>` / `ARB_<K>` / `ARBITER_<K>` to
  # `ARCHETO_<K>` only for the keys in REWRITE_KEYS. That is safe only while
  # every reader of `<K>` goes through `Archeto.Env` (which reads `ARCHETO_<K>`
  # first): a direct `System.get_env("WARDMAST_<K>")` or a shell `$WARDMAST_<K>`
  # would silently lose the setting after the migration.
  test "every key the script renames is read only through Archeto.Env" do
    [_, names] = Regex.run(~r/REWRITE_KEYS="([^"]+)"/, File.read!(@script))
    keys = String.split(names)
    refute Enum.any?(keys, &String.contains?(&1, "CLOAK_KEY")), "cloak keys are never renamed"

    sources =
      for dir <- ["apps/archeto/lib", "apps/archeto_cli/lib", "apps/archeto_web/lib", "config"],
          file <-
            Path.wildcard(Path.join([@root, dir, "**/*.{ex,exs,eex}"])) ++
              Path.wildcard(Path.join(@root, "rel/**/*")),
          File.regular?(file),
          do: {Path.relative_to(file, @root), File.read!(file)}

    # A file that spells the whole chain itself (rel/env.sh.eex's data-home
    # block) reads the ARCHETO_ name too, and passes.
    offenders =
      for key <- keys,
          prefix <- ~w(WARDMAST_ ARB_ ARBITER_),
          name = prefix <> key,
          direct = ~r/(System\.(get_env|fetch_env!?)\(\s*"#{name}"|\$\{?#{name}\b)/,
          {file, body} <- sources,
          Regex.match?(direct, body),
          not String.contains?(body, "ARCHETO_" <> key),
          do: "#{file}: reads #{name} directly, never ARCHETO_#{key}"

    assert offenders == [], Enum.join(offenders, "\n")

    readers =
      for key <- keys,
          not Enum.any?(sources, fn {_, body} -> body =~ "WARDMAST_#{key}" end),
          do: key

    assert readers == [], "nothing reads these under their WARDMAST_ name: #{inspect(readers)}"
  end

  test "what the move leaves in a checkout is git-ignored" do
    # The env file holds SECRET_KEY_BASE and the cloak key; .wardmast.env becomes
    # .archeto.env. The launcher's backup is parked next to it.
    for name <- ~w(.archeto.env .archeto.env.pre-migrate .archeto.env.backup
                   .wardmast.env .wardmast.env.pre-migrate .wardmast.env.rolled-back
                   .run-server.sh.pre-archeto) do
      assert {_, 0} = System.cmd("git", ["-C", @root, "check-ignore", "--no-index", "-q", name]),
             "#{name} is not git-ignored"
    end
  end
end
