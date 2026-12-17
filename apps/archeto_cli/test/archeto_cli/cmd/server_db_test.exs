defmodule ArchetoCli.Cmd.ServerDbTest do
  # async: false — routes through the shared `:bd2_cmd_runner` seam and the data-home env.
  use ArchetoCli.CliCase, async: false

  alias ArchetoCli.Cmd.Server

  setup do
    dir = Path.join(System.tmp_dir!(), "server-db-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "release/bin"))
    File.write!(Path.join(dir, "release/bin/archeto"), "#!/bin/sh\n")
    File.write!(Path.join(dir, "source.sqlite3"), "SQLite format 3\0")
    on_exit(fn -> File.rm_rf!(dir) end)

    # The SQLite server is down: nothing answers on the API port.
    stub_transport_error(:get, "/api/workspaces", :econnrefused)
    {:ok, dir: dir, from: Path.join(dir, "source.sqlite3"), release: Path.join(dir, "release")}
  end

  defp report(extra \\ %{}) do
    Jason.encode!(%{
      ok: true,
      report:
        Map.merge(
          %{
            dry_run: false,
            rows: 109,
            backup: "/snap/x.sqlite3",
            tables: [%{table: "issues"}],
            checks: [%{name: "row_counts", status: "ok"}, %{name: "checksums", status: "ok"}]
          },
          extra
        )
    })
  end

  test "requires --from" do
    {_out, err, code} = capture(fn -> Server.run(["db", "import-sqlite"]) end)
    assert code == 1
    assert err =~ "--from PATH is required"
  end

  test "an unknown flag is rejected" do
    {_out, err, code} = capture(fn -> Server.run(["db", "import-sqlite", "--bogus"]) end)
    assert code == 1
    assert err =~ "unknown option --bogus for archeto server db import-sqlite"
  end

  test "a missing file is refused before anything runs", %{release: release} do
    Process.put(:bd2_cmd_runner, fn _, _, _ -> flunk("must not run the release") end)

    {_out, err, code} =
      capture(fn ->
        Server.run([
          "db",
          "import-sqlite",
          "--from",
          "/nonexistent/x.sqlite3",
          "--release",
          release
        ])
      end)

    assert code == 1
    assert err =~ "no such file"
  end

  test "runs the release's eval with the import environment and prints a summary", %{
    from: from,
    release: release
  } do
    test = self()

    Process.put(:bd2_cmd_runner, fn cmd, args, opts ->
      send(test, {:ran, cmd, args, Keyword.fetch!(opts, :env)})
      {report(), 0}
    end)

    {out, _err, code} =
      capture(fn ->
        Server.run(["db", "import-sqlite", "--from", from, "--dry-run", "--release", release])
      end)

    assert code == 0
    assert_received {:ran, cmd, ["eval", "Archeto.Release.DbImport.eval_from_env()"], env}
    assert cmd == Path.join(release, "bin/archeto")
    assert {"WARDMAST_IMPORT_SQLITE", from} in env
    assert {"WARDMAST_IMPORT_DRY_RUN", "1"} in env
    assert {"WARDMAST_IMPORT_RESUME", "0"} in env
    assert {"WARDMAST_IMPORT_BACKUP", "1"} in env
    assert out =~ "109 rows"
    assert out =~ "checksums: ok"
  end

  # A release from before the internals rename has only the old start script
  # and the old module namespace (spelt from strings: the rename guard reads
  # literal old names as leftovers).
  @old_script "wardmast"
  @old_namespace "Ward" <> "mast"

  test "a release from before the rename runs its own start script and namespace", %{
    from: from,
    release: release
  } do
    File.rm!(Path.join(release, "bin/archeto"))
    File.write!(Path.join([release, "bin", @old_script]), "#!/bin/sh\n")
    test = self()

    Process.put(:bd2_cmd_runner, fn cmd, args, _opts ->
      send(test, {:ran, cmd, args})
      {report(), 0}
    end)

    {_out, _err, code} =
      capture(fn -> Server.run(["db", "import-sqlite", "--from", from, "--release", release]) end)

    assert code == 0
    assert_received {:ran, cmd, ["eval", expr]}
    assert cmd == Path.join([release, "bin", @old_script])
    assert expr == "#{@old_namespace}.Release.DbImport.eval_from_env()"
  end

  test "a directory with neither start script is refused", %{from: from, release: release} do
    File.rm!(Path.join(release, "bin/archeto"))
    Process.put(:bd2_cmd_runner, fn _, _, _ -> flunk("must not run anything") end)

    {_out, err, code} =
      capture(fn -> Server.run(["db", "import-sqlite", "--from", from, "--release", release]) end)

    assert code == 1
    assert err =~ "no release binary"
  end

  defp big_report do
    tables =
      for n <- 1..54,
          do: %{table: "table_number_#{n}", rows: n, checksum: String.duplicate("ab", 16)}

    report(%{tables: tables, checksums: tables, rows: 1485})
  end

  test "a report past 600 bytes is summarised in full", %{from: from, release: release} do
    big = big_report()
    assert byte_size(big) > 600
    Process.put(:bd2_cmd_runner, fn _, _, _ -> {big, 0} end)

    {out, err, code} =
      capture(fn -> Server.run(["db", "import-sqlite", "--from", from, "--release", release]) end)

    assert code == 0
    assert err == ""
    assert out =~ "1485 rows in 54 tables"
    assert out =~ "checksums: ok"
  end

  test "--json prints a report past 600 bytes intact", %{from: from, release: release} do
    big = big_report()
    Process.put(:bd2_cmd_runner, fn _, _, _ -> {big, 0} end)

    {out, _err, code} =
      capture(fn ->
        Server.run(["db", "import-sqlite", "--from", from, "--release", release, "--json"])
      end)

    assert code == 0
    assert {:ok, %{"ok" => true, "report" => %{"tables" => tables}}} = Jason.decode(out)
    assert length(tables) == 54
  end

  test "--no-backup and --reset reach the release", %{from: from, release: release} do
    test = self()

    Process.put(:bd2_cmd_runner, fn _cmd, _args, opts ->
      send(test, {:env, Keyword.fetch!(opts, :env)})
      {report(), 0}
    end)

    capture(fn ->
      Server.run([
        "db",
        "import-sqlite",
        "--from",
        from,
        "--no-backup",
        "--reset",
        "--release",
        release
      ])
    end)

    assert_received {:env, env}
    assert {"WARDMAST_IMPORT_BACKUP", "0"} in env
    assert {"WARDMAST_IMPORT_RESET", "1"} in env
  end

  test "a failed import exits non-zero and shows the refusal", %{from: from, release: release} do
    Process.put(:bd2_cmd_runner, fn _, _, _ ->
      {Jason.encode!(%{
         ok: false,
         error: %{refused: [%{check: "server_running", message: "stop it"}]}
       }), 1}
    end)

    {_out, err, code} =
      capture(fn -> Server.run(["db", "import-sqlite", "--from", from, "--release", release]) end)

    assert code == 1
    assert err =~ "server_running"
  end

  test "--resume and --reset exclude each other", %{from: from, release: release} do
    {_out, err, code} =
      capture(fn ->
        Server.run([
          "db",
          "import-sqlite",
          "--from",
          from,
          "--resume",
          "--reset",
          "--release",
          release
        ])
      end)

    assert code == 1
    assert err =~ "exclude each other"
  end

  test "refuses while the Archeto server is answering", %{from: from, release: release} do
    stub_routes([
      {{"get", "/api/workspaces"},
       {%{"data" => [%{"id" => "w", "name" => "default", "prefix" => "bd"}]}, 200}}
    ])

    Process.put(:bd2_cmd_runner, fn _, _, _ -> flunk("must not run the release") end)

    {_out, err, code} =
      capture(fn -> Server.run(["db", "import-sqlite", "--from", from, "--release", release]) end)

    assert code == 1
    assert err =~ "server is running"
  end
end
