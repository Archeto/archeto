defmodule ArchetoCli.Cmd.Doctor.DataHomeTest do
  @moduledoc """
  bd-dt5f6c: the doctor check that the CLI, the installed unit/plist and the
  running server agree on one data home. Every input is a fixture.
  """
  use ExUnit.Case, async: true

  alias ArchetoCli.Cmd.Doctor.Checks.Result
  alias ArchetoCli.Cmd.Doctor.DataHome

  @moduletag :tmp_dir

  defp plist!(dir, home) do
    pin =
      if home,
        do: """
            <key>EnvironmentVariables</key>
            <dict>
              <key>WARDMAST_DATA_HOME</key>
              <string>#{home}</string>
              <key>ARB_DATA_HOME</key>
              <string>#{home}</string>
            </dict>
        """,
        else: "<key>EnvironmentVariables</key><dict><key>HOME</key><string>/x</string></dict>"

    path = Path.join(dir, "dev.wardmast.plist")
    File.write!(path, "<plist><dict>#{pin}</dict></plist>")
    path
  end

  defp unit!(dir, home) do
    path = Path.join(dir, "wardmast.service")
    pin = if home, do: "Environment=WARDMAST_DATA_HOME=#{home}\n", else: ""
    File.write!(path, "[Service]\n#{pin}ExecStart=/x\n")
    path
  end

  defp server(home, extra \\ %{}) do
    Map.merge(
      %{
        "data_home" => home,
        "database_path" => Path.join(home, "arbiter.sqlite3"),
        "pid_file_path" => Path.join(home, "wardmast.pid")
      },
      extra
    )
  end

  defp run(opts),
    do: DataHome.check(Keyword.merge([current_target: nil, desktop: nil], opts))

  test "CLI, plist, systemd unit and server all agree: green", %{tmp_dir: dir} do
    home = Path.join(dir, ".wardmast")

    for unit <- [plist!(dir, home), unit!(dir, home)] do
      assert %Result{status: :ok} =
               run(cli_home: home, unit_file: unit, server: server(home))
    end
  end

  test "the plist pins a different home than the CLI resolves: red, names both paths", %{
    tmp_dir: dir
  } do
    r = run(cli_home: "/cli/home", unit_file: plist!(dir, "/pinned/home"), server: nil)

    assert r.status == :fail
    assert r.detail =~ "/cli/home"
    assert r.detail =~ "/pinned/home"
    assert r.hint =~ "WARDMAST_DATA_HOME"
    assert r.hint =~ "archeto install service"
    assert r.hint =~ "archeto restart"
    refute r.hint =~ "arb install service"
    refute r.hint =~ "arb restart"
  end

  test "a legacy plist with no pin warns to re-run the installer", %{tmp_dir: dir} do
    r = run(cli_home: "/h", unit_file: plist!(dir, nil), server: nil)

    assert r.status == :warn
    assert r.detail =~ "archeto install service"
    refute r.detail =~ "arb install service"
  end

  test "a dev-mode unit with no pin is not legacy; server compared to the CLI", %{tmp_dir: dir} do
    path = Path.join(dir, "wardmast.service")

    File.write!(
      path,
      "[Unit]\nDescription=Archeto [dev-mode source checkout]\n[Service]\nEnvironment=ARB_HOME=/x\nExecStart=/bin/sh /x/.run-server.sh\n"
    )

    assert %Result{status: :ok} = run(cli_home: "/h", unit_file: path, server: server("/h"))

    assert %Result{status: :fail} =
             run(cli_home: "/h", unit_file: path, server: server("/srv/other"))
  end

  test "the server reports a different home than the plist pins: red", %{tmp_dir: dir} do
    r = run(cli_home: "/h", unit_file: plist!(dir, "/h"), server: server("/srv/other"))

    assert r.status == :fail
    assert r.detail =~ "/srv/other"
    assert r.detail =~ "/h"
  end

  test "an explicit DATABASE_PATH outside the home is reported, not red", %{tmp_dir: dir} do
    home = Path.join(dir, ".wardmast")

    r =
      run(
        cli_home: home,
        unit_file: unit!(dir, home),
        server: server(home, %{"database_path" => "/elsewhere/db.sqlite3"})
      )

    assert r.status == :warn
    assert r.detail =~ "/elsewhere/db.sqlite3"
    assert r.detail =~ "DATABASE_PATH"
  end

  test "current pointing outside the data home is red", %{tmp_dir: dir} do
    home = Path.join(dir, ".wardmast")

    r =
      DataHome.check(
        cli_home: home,
        unit_file: unit!(dir, home),
        server: server(home),
        current_target: "/other/releases/1.0",
        desktop: nil
      )

    assert r.status == :fail
    assert r.detail =~ "/other/releases/1.0"
  end

  test "no installed unit and no reachable server: nothing to compare, green", %{tmp_dir: dir} do
    assert %Result{status: :ok} = run(cli_home: dir, unit_file: nil, server: nil)
  end

  test "a Postgres-flavour server has no database file: no outside-home warning, says so", %{
    tmp_dir: dir
  } do
    home = Path.join(dir, ".wardmast")

    srv =
      server(home, %{
        "database_path" => nil,
        "database" => %{"flavour" => "postgres", "host" => "db.internal"}
      })

    r = run(cli_home: home, unit_file: unit!(dir, home), server: srv)

    assert r.status == :ok
    assert r.detail =~ "Postgres"
    assert r.detail =~ "no database file"
  end

  describe "after the R5 move (scripts/migrate-to-archeto.sh)" do
    defp write!(dir, name, body) do
      path = Path.join(dir, name)
      File.write!(path, body)
      path
    end

    test "an ARCHETO_DATA_HOME pin is read, and wins over the WARDMAST_ spelling", %{tmp_dir: dir} do
      home = Path.join(dir, ".archeto")

      unit =
        write!(dir, "archeto.service", """
        [Service]
        Environment=ARB_DATA_HOME=/old/arb
        Environment=ARCHETO_DATA_HOME=#{home}
        Environment=WARDMAST_DATA_HOME=/old/ward
        ExecStart=/x
        """)

      assert %Result{status: :ok} = run(cli_home: home, unit_file: unit, server: server(home))

      r = run(cli_home: "/old/ward", unit_file: unit, server: nil)
      assert r.status == :fail
      assert r.detail =~ "ARCHETO_DATA_HOME=#{home}"
    end

    test "a plist pin under ARCHETO_DATA_HOME is read", %{tmp_dir: dir} do
      home = Path.join(dir, ".archeto")

      plist =
        write!(dir, "com.archeto.server.plist", """
        <plist><dict><key>EnvironmentVariables</key><dict>
          <key>ARCHETO_DATA_HOME</key>
          <string>#{home}</string>
        </dict></dict></plist>
        """)

      assert %Result{status: :ok} = run(cli_home: home, unit_file: plist, server: server(home))
    end

    test "an empty winning spelling falls through, as the server does", %{tmp_dir: dir} do
      home = Path.join(dir, ".wardmast")

      unit =
        write!(dir, "wardmast.service", """
        [Service]
        Environment=ARCHETO_DATA_HOME=
        Environment=WARDMAST_DATA_HOME=#{home}
        """)

      assert %Result{status: :ok} = run(cli_home: home, unit_file: unit, server: server(home))
    end

    test "multi-assignment Environment= lines, quoting and %h are understood", %{tmp_dir: dir} do
      home = Path.join(dir, ".archeto")

      unit =
        write!(dir, "archeto.service", """
        [Service]
        Environment="ARCHETO_DATA_HOME=%h/.archeto" "WARDMAST_HOST=http://127.0.0.1:4848"
        """)

      assert %Result{status: :ok} =
               run(cli_home: home, unit_file: unit, server: server(home), user_home: dir)
    end

    test "a later drop-in overrides the unit's pin, as systemd applies it", %{tmp_dir: dir} do
      home = Path.join(dir, ".archeto")
      unit = write!(dir, "archeto.service", "[Service]\nEnvironment=ARCHETO_DATA_HOME=/stale\n")
      File.mkdir_p!(Path.join(dir, "archeto.service.d"))

      write!(
        dir,
        "archeto.service.d/home.conf",
        "[Service]\nEnvironment=ARCHETO_DATA_HOME=#{home}\n"
      )

      assert %Result{status: :ok} = run(cli_home: home, unit_file: unit, server: server(home))
    end

    # ~/.wardmast is left as a symlink to ~/.archeto: a shell that still exports
    # WARDMAST_DATA_HOME=~/.wardmast reaches the same database. Not a split
    # brain, but it must move before the symlink is retired (R8).
    test "a home reached through the ~/.wardmast symlink warns, not fails", %{tmp_dir: dir} do
      home = Path.join(dir, ".archeto")
      File.mkdir_p!(home)
      File.ln_s!(".archeto", Path.join(dir, ".wardmast"))
      via_link = Path.join(dir, ".wardmast")

      unit = write!(dir, "archeto.service", "[Service]\nEnvironment=ARCHETO_DATA_HOME=#{home}\n")

      r = run(cli_home: via_link, unit_file: unit, server: server(home))
      assert r.status == :warn
      assert r.detail =~ via_link
      assert r.detail =~ "symlink"
      refute r.detail =~ "outside the data home"

      # The server and the database are seen through the link too: still one home.
      r = run(cli_home: home, unit_file: unit, server: server(via_link))
      assert r.status == :warn
      refute r.detail =~ "split-brain"
    end
  end

  describe "a desktop app release running on this machine (bd-pc2vz2)" do
    defp release(home), do: %{home: home, pid: 4242, port: 57282}

    test "a CLI that resolved a different home is red, naming both and the variable", %{
      tmp_dir: dir
    } do
      cli = Path.join(dir, ".archeto")
      app = Path.join(dir, "Application Support/Wardmast")

      r = run(cli_home: cli, unit_file: nil, server: nil, desktop: release(app))

      assert r.status == :fail
      assert r.detail =~ cli
      assert r.detail =~ app
      assert r.detail =~ "57282"
      assert r.hint =~ "WARDMAST_DATA_HOME"
      assert r.hint =~ app
      refute r.hint =~ "install service"
    end

    test "in the home the CLI resolved: green", %{tmp_dir: dir} do
      assert %Result{status: :ok} =
               run(cli_home: dir, unit_file: nil, server: nil, desktop: release(dir))
    end

    test "reached through a symlink: still one home", %{tmp_dir: dir} do
      home = Path.join(dir, ".archeto")
      File.mkdir_p!(home)
      link = Path.join(dir, "link")
      File.ln_s!(".archeto", link)

      assert %Result{status: :ok} =
               run(cli_home: home, unit_file: nil, server: nil, desktop: release(link))
    end

    test "beside a server that uses the CLI's home: two installs, a warning", %{tmp_dir: dir} do
      cli = Path.join(dir, ".archeto")
      app = Path.join(dir, "app")

      r = run(cli_home: cli, unit_file: nil, server: server(cli), desktop: release(app))

      assert r.status == :warn
      assert r.detail =~ app
      assert r.hint =~ "WARDMAST_DATA_HOME"
    end
  end
end
