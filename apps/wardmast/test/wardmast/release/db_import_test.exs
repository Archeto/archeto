defmodule Wardmast.Release.DbImportTest do
  @moduledoc """
  The SQLite -> Postgres import end to end (PG-8, bd-88j3e1): a head-schema SQLite
  file with rows in every table is imported into a freshly migrated Postgres
  database and verified; every preflight refusal, `--dry-run`, resume and reset.

  Each test gets its own scratch Postgres database (created and migrated through
  `Wardmast.Release.DbImport.Scratch`), so none touches the suite's sandboxed one.
  """
  use ExUnit.Case, async: false

  alias Wardmast.Release.DbImport
  alias Wardmast.Release.DbImport.Preflight
  alias Wardmast.Release.DbImport.Scratch
  alias Wardmast.Release.DbImport.Source
  alias Wardmast.Release.DbImport.Target
  alias Wardmast.Test.SqliteImportFixture

  # Postgres, plus the SQLite *file* built by SqliteImportFixture (no SQLite repo).
  @moduletag :postgres_flavour
  @moduletag timeout: 300_000

  setup do
    dir = Path.join(System.tmp_dir!(), "dbimport-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, admin} = Target.connect(DbImport.repo_options())
    # The connection is linked to the test process and goes down with it.
    {:ok, dir: dir, admin: admin, source: Path.join(dir, "source.sqlite3")}
  end

  # Run `fun` against a migrated, empty scratch database. `fun` gets the connection
  # options and a connected Postgrex pid.
  defp with_target(fun) do
    Scratch.with_database(DbImport.repo_options(), fn opts ->
      {:ok, pg} = Target.connect(opts)

      try do
        fun.(opts, pg)
      after
        GenServer.stop(pg)
      end
    end)
  end

  defp build_source(source, pg) do
    tables = Target.tables(pg)
    fks = Target.foreign_keys(pg)
    SqliteImportFixture.create_schema(source)
    inserted = SqliteImportFixture.fill(source, tables, fks)
    {tables, inserted}
  end

  defp import!(source, opts, extra \\ []) do
    DbImport.run([source: source, target: opts, backup: false] ++ extra)
  end

  defp refused({:error, {:refused, failures}}), do: Enum.map(failures, & &1.check)

  defp sqlite_count(source, table) do
    {:ok, conn} = Source.open(source)
    {count, _} = Source.stats(conn, table)
    Source.close(conn)
    count
  end

  describe "a full import" do
    test "copies every table and verifies: counts, checksums, no duplicate transitions, Cloak decrypts",
         %{source: source} do
      {:ok, report} =
        with_target(fn opts, pg ->
          {tables, inserted} = build_source(source, pg)

          # The fixture really covers every table, and the Cloak columns.
          for table <- tables,
              do: assert(inserted[table.name] != [], "no fixture rows for #{table.name}")

          assert Enum.any?(tables, fn t -> Enum.any?(t.columns, &(&1.type == :bytea)) end)

          # SQLite's own triggers wrote some ticket_transitions beside the fixture's.
          assert sqlite_count(source, "ticket_transitions") > 0

          result = import!(source, opts)
          assert {:ok, %{ok: true}} = result

          # Independent of the verifier: counts straight from both sides.
          for table <- tables do
            assert [[sqlite_count(source, table.name)]] ==
                     Target.query!(pg, "SELECT count(*) FROM #{Target.quote_ident(table.name)}"),
                   "row count of #{table.name}"
          end

          # The importer leaves nothing of its own behind.
          assert [[nil]] =
                   Target.query!(pg, "SELECT to_regclass($1)::text", [Preflight.progress_table()])

          result
        end)

      assert report.ok

      assert Enum.map(report.checks, &{&1.name, &1.status}) == [
               row_counts: :ok,
               checksums: :ok,
               ticket_transitions: :ok,
               foreign_keys: :ok,
               cloak_decrypt: :ok,
               boot_smoke: :ok
             ]

      assert report.rows > 0
      assert Enum.all?(report.tables, &is_binary(&1.checksum))
    end

    test "values arrive in their Postgres types, byte for byte", %{source: source} do
      with_target(fn opts, pg ->
        build_source(source, pg)
        assert {:ok, %{ok: true}} = import!(source, opts)

        {:ok, conn} = Source.open(source)

        [[id, created, config, secrets]] =
          Source.query!(
            conn,
            "SELECT id, created_at, config, encrypted_secrets FROM workspaces ORDER BY rowid LIMIT 1"
          )

        Source.close(conn)

        [[pg_id, pg_created, pg_config, pg_secrets]] =
          Target.query!(
            pg,
            "SELECT id::text, created_at::text, config::text, encrypted_secrets FROM workspaces WHERE id = $1::text::uuid",
            [id]
          )

        assert pg_id == String.downcase(id)
        assert pg_created == created |> String.replace("T", " ")
        assert Jason.decode!(pg_config) == Jason.decode!(config)
        assert pg_secrets == secrets
        assert {:ok, _} = secrets |> Base.decode64!() |> Wardmast.Vault.decrypt()

        # Arrays and booleans.
        assert [[true]] = Target.query!(pg, "SELECT bool_or(auto_close IS NOT NULL) FROM issues")

        assert [[["a1", "é✓", "c"]]] =
                 Target.query!(pg, "SELECT permissions FROM issues ORDER BY created_at LIMIT 1")
      end)
    end

    test "NULL in a column SQLite left nullable and Postgres made NOT NULL takes the default", %{
      source: source
    } do
      {:ok, report} =
        with_target(fn opts, pg ->
          build_source(source, pg)

          # worker_run_steps.source, issues.verify_after_deploy, skills.managed_by: NOT NULL in Postgres.
          {:ok, conn} = Source.open(source)

          nullable =
            Source.query!(conn, "SELECT count(*) FROM issues WHERE verify_after_deploy IS NULL")

          Source.close(conn)
          assert [[n]] = nullable
          assert n >= 1

          result = import!(source, opts)

          assert [[0]] =
                   Target.query!(
                     pg,
                     "SELECT count(*) FROM issues WHERE verify_after_deploy IS NULL"
                   )

          result
        end)

      assert report.ok

      assert Enum.any?(
               report.defaulted,
               &(&1.table == "issues" and &1.column == "verify_after_deploy")
             )
    end

    test "the sequences move past what was copied, so the server's next write does not collide",
         %{source: source} do
      with_target(fn opts, pg ->
        build_source(source, pg)
        assert {:ok, %{ok: true}} = import!(source, opts)

        [[max_seq]] = Target.query!(pg, "SELECT max(seq) FROM ticket_transitions")

        [[next]] =
          Target.query!(pg, "SELECT nextval(pg_get_serial_sequence('ticket_transitions', 'seq'))")

        assert next > max_seq
      end)
    end

    test "the triggers are live again after the import: a new issue adds exactly one transition",
         %{source: source} do
      with_target(fn opts, pg ->
        build_source(source, pg)
        assert {:ok, %{ok: true}} = import!(source, opts)

        [[before]] = Target.query!(pg, "SELECT count(*) FROM ticket_transitions")
        [[workspace]] = Target.query!(pg, "SELECT id FROM workspaces LIMIT 1")

        Target.query!(
          pg,
          "INSERT INTO issues (id, title, workspace_id, rank, created_at, updated_at) VALUES (gen_random_uuid(), 'after', $1, 1, now(), now())",
          [workspace]
        )

        assert [[before + 1]] == Target.query!(pg, "SELECT count(*) FROM ticket_transitions")
      end)
    end

    test "a snapshot of the SQLite file is taken first (and the file is not modified)", %{
      source: source,
      dir: dir
    } do
      with_target(fn opts, pg ->
        build_source(source, pg)
        before = File.read!(source)

        assert {:ok, %{ok: true, backup: backup}} =
                 DbImport.run(source: source, target: opts, backup_dir: Path.join(dir, "snaps"))

        assert File.regular?(backup)
        assert backup =~ "wardmast-pre-pgimport-"
        assert :ok = Source.integrity_check(backup)
        assert File.read!(source) == before
      end)
    end
  end

  describe "verification catches a bad copy" do
    test "a changed value in Postgres fails the checksum", %{source: source} do
      with_target(fn opts, pg ->
        build_source(source, pg)
        assert {:ok, %{ok: true}} = import!(source, opts)

        {:ok, plan} = fresh_plan(source, pg)

        Target.query!(
          pg,
          "UPDATE workspaces SET name = name || 'x' WHERE id = (SELECT id FROM workspaces LIMIT 1)"
        )

        {checks, _} = Wardmast.Release.DbImport.Verify.run(source, pg, plan)
        assert Enum.find(checks, &(&1.name == :checksums)).status == :failed
        assert Enum.find(checks, &(&1.name == :row_counts)).status == :ok
      end)
    end

    test "an extra or missing row fails the counts", %{source: source} do
      with_target(fn opts, pg ->
        build_source(source, pg)
        assert {:ok, %{ok: true}} = import!(source, opts)

        {:ok, plan} = fresh_plan(source, pg)

        Target.query!(
          pg,
          "DELETE FROM ticket_transitions WHERE id = (SELECT id FROM ticket_transitions LIMIT 1)"
        )

        {checks, _} = Wardmast.Release.DbImport.Verify.run(source, pg, plan)
        assert Enum.find(checks, &(&1.name == :row_counts)).status == :failed
        assert Enum.find(checks, &(&1.name == :ticket_transitions)).status == :failed
      end)
    end

    test "an orphan in Postgres fails the foreign keys", %{source: source} do
      with_target(fn opts, pg ->
        build_source(source, pg)
        assert {:ok, %{ok: true}} = import!(source, opts)

        {:ok, plan} = fresh_plan(source, pg)
        Target.query!(pg, "SET session_replication_role = replica")

        Target.query!(
          pg,
          "DELETE FROM workspaces WHERE id = (SELECT workspace_id FROM skills LIMIT 1)"
        )

        {checks, _} = Wardmast.Release.DbImport.Verify.run(source, pg, plan)
        assert Enum.find(checks, &(&1.name == :foreign_keys)).status == :failed
      end)
    end

    test "a ciphertext that does not decrypt fails the Cloak check", %{source: source} do
      with_target(fn opts, pg ->
        build_source(source, pg)
        assert {:ok, %{ok: true}} = import!(source, opts)

        {:ok, plan} = fresh_plan(source, pg)

        {checks, _} =
          Wardmast.Release.DbImport.Verify.run(source, pg, plan, decrypt: fn _ -> false end)

        assert %{status: :failed, detail: %{failed: [_ | _]}} =
                 Enum.find(checks, &(&1.name == :cloak_decrypt))
      end)
    end
  end

  # A plan as the preflight builds it, for a database that is already imported.
  defp fresh_plan(source, pg) do
    {:ok, conn} = Source.open(source)
    tables = Target.tables(pg, [Preflight.progress_table()])

    plan = %{
      tables: tables,
      fks: Target.foreign_keys(pg),
      source_tables: Map.new(Source.tables(conn), &{&1, Source.columns(conn, &1)}),
      defaulted: %{},
      progress: %{},
      fingerprint: "x"
    }

    Source.close(conn)
    {:ok, plan}
  end

  describe "preflight refusals" do
    test "the server is running (another connection holds the file)", %{source: source} do
      with_target(fn opts, pg ->
        build_source(source, pg)
        {:ok, server} = Exqlite.Sqlite3.open(source)
        :ok = Exqlite.Sqlite3.execute(server, "PRAGMA journal_mode = WAL")
        {:ok, _} = Source.query(server, "SELECT count(*) FROM sqlite_master")

        assert :server_running in refused(import!(source, opts))
        # nothing was written
        assert [[0]] = Target.query!(pg, "SELECT count(*) FROM workspaces")

        Exqlite.Sqlite3.close(server)
        assert {:ok, %{ok: true}} = import!(source, opts)
      end)
    end

    test "the target is not empty", %{source: source} do
      with_target(fn opts, pg ->
        build_source(source, pg)
        Target.query!(pg, "INSERT INTO installation_settings DEFAULT VALUES")

        assert {:error, {:refused, failures}} = import!(source, opts)
        assert [%{check: :target_not_empty, message: message}] = failures
        assert message =~ "installation_settings"
        assert [[0]] = Target.query!(pg, "SELECT count(*) FROM workspaces")
      end)
    end

    test "rows with a foreign key pointing nowhere (orphans)", %{source: source} do
      with_target(fn opts, pg ->
        build_source(source, pg)
        {:ok, conn} = Exqlite.Sqlite3.open(source)
        :ok = Exqlite.Sqlite3.execute(conn, "PRAGMA foreign_keys = OFF")

        :ok =
          Exqlite.Sqlite3.execute(
            conn,
            "UPDATE skills SET workspace_id = '00000000-0000-0000-0000-00000000dead'"
          )

        Exqlite.Sqlite3.close(conn)

        assert {:error, {:refused, [%{check: :orphans, message: message}]}} =
                 import!(source, opts)

        assert message =~ "skills"
        assert [[0]] = Target.query!(pg, "SELECT count(*) FROM workspaces")
      end)
    end

    test "a SQLCipher file", %{source: source} do
      with_target(fn opts, _pg ->
        File.write!(source, :crypto.strong_rand_bytes(8192))
        assert [:sqlcipher] == refused(import!(source, opts))
      end)
    end

    test "the SQLite schema is not at head (a migration missing, or one from the future)", %{
      source: source
    } do
      with_target(fn opts, pg ->
        build_source(source, pg)
        {:ok, conn} = Exqlite.Sqlite3.open(source)

        :ok =
          Exqlite.Sqlite3.execute(
            conn,
            "DELETE FROM schema_migrations WHERE version = 20261211200000"
          )

        Exqlite.Sqlite3.close(conn)

        assert {:error, {:refused, [%{check: :schema_not_at_head, message: message}]}} =
                 import!(source, opts)

        assert message =~ "not at head"

        {:ok, conn} = Exqlite.Sqlite3.open(source)

        :ok =
          Exqlite.Sqlite3.execute(
            conn,
            "INSERT INTO schema_migrations (version) VALUES (20261211200000), (29991231000000)"
          )

        Exqlite.Sqlite3.close(conn)
        assert [:schema_not_at_head] == refused(import!(source, opts))
      end)
    end

    test "the target is not migrated", %{source: source} do
      Scratch.with_database(DbImport.repo_options(), fn opts ->
        {:ok, pg} = Target.connect(opts)
        Target.query!(pg, "DELETE FROM schema_migrations WHERE version = 20261211200000")
        GenServer.stop(pg)
        SqliteImportFixture.create_schema(source)

        assert [:target_not_migrated] == refused(import!(source, opts))
      end)
    end

    test "a NULL Postgres cannot take (NOT NULL, no constant default)", %{source: source} do
      with_target(fn opts, pg ->
        # Tighten one column the file leaves NULL on its second row.
        Target.query!(pg, "ALTER TABLE issues ALTER COLUMN attention_cause SET NOT NULL")
        build_source(source, pg)

        assert {:error, {:refused, failures}} = import!(source, opts)

        assert Enum.any?(
                 failures,
                 &(&1.check == :null_violation and &1.message =~ "issues.attention_cause")
               )

        assert [[0]] = Target.query!(pg, "SELECT count(*) FROM workspaces")
      end)
    end

    test "every failing check is reported together", %{source: source} do
      with_target(fn opts, pg ->
        build_source(source, pg)
        Target.query!(pg, "INSERT INTO installation_settings DEFAULT VALUES")
        {:ok, conn} = Exqlite.Sqlite3.open(source)

        :ok =
          Exqlite.Sqlite3.execute(
            conn,
            "DELETE FROM schema_migrations WHERE version = 20261211200000"
          )

        Exqlite.Sqlite3.close(conn)

        assert Enum.sort([:schema_not_at_head, :target_not_empty]) ==
                 Enum.sort(refused(import!(source, opts)))
      end)
    end
  end

  describe "--dry-run" do
    defp databases(admin),
      do: admin |> Target.query!("SELECT datname FROM pg_database ORDER BY 1") |> List.flatten()

    test "imports and verifies into a scratch database and leaves no database behind", %{
      source: source,
      admin: admin
    } do
      {:ok, :built} =
        with_target(fn _opts, pg ->
          build_source(source, pg)
          {:ok, :built}
        end)

      target = DbImport.repo_options()
      before = databases(admin)

      assert {:ok, %{ok: true, dry_run: true, backup: nil} = report} =
               DbImport.run(source: source, target: target, dry_run: true)

      assert report.rows > 0
      assert Enum.all?(report.checks, &(&1.status in [:ok, :skipped]))
      assert databases(admin) == before
      assert Scratch.leftovers(admin) == []
    end

    test "a refused dry run drops its scratch database too", %{source: source, admin: admin} do
      File.write!(source, :crypto.strong_rand_bytes(8192))
      before = databases(admin)

      assert [:sqlcipher] ==
               refused(
                 DbImport.run(source: source, target: DbImport.repo_options(), dry_run: true)
               )

      assert databases(admin) == before
    end

    test "the real target is never touched by a dry run", %{source: source} do
      with_target(fn opts, pg ->
        build_source(source, pg)
        assert {:ok, %{ok: true, dry_run: true}} = import!(source, opts, dry_run: true)

        assert [[0]] = Target.query!(pg, "SELECT count(*) FROM workspaces")

        assert [[nil]] =
                 Target.query!(pg, "SELECT to_regclass($1)::text", [Preflight.progress_table()])
      end)
    end
  end

  describe "resume and reset" do
    # Poison one issue's title so the copy stops partway through, after earlier tables.
    defp poison(source) do
      {:ok, conn} = Exqlite.Sqlite3.open(source)

      :ok =
        Exqlite.Sqlite3.execute(
          conn,
          "UPDATE issues SET title = CAST(x'ff' AS TEXT) WHERE rowid = (SELECT max(rowid) FROM issues)"
        )

      Exqlite.Sqlite3.close(conn)
    end

    defp heal(source) do
      {:ok, conn} = Exqlite.Sqlite3.open(source)

      :ok =
        Exqlite.Sqlite3.execute(
          conn,
          "UPDATE issues SET title = 'healed' WHERE hex(title) = 'FF'"
        )

      Exqlite.Sqlite3.close(conn)
    end

    test "a copy that stops can be resumed without duplicating or skipping rows", %{
      source: source
    } do
      with_target(fn opts, pg ->
        build_source(source, pg)
        poison(source)

        assert {:error, {:copy_failed, {:convert, "issues", "title", _rowid, :invalid_utf8}}} =
                 import!(source, opts, batch_size: 1)

        # Earlier tables are in, and recorded as done; the failing one is not.
        assert [[done]] =
                 Target.query!(
                   pg,
                   "SELECT count(*) FROM #{Preflight.progress_table()} WHERE done"
                 )

        assert done > 0

        # Without --resume the leftovers are refused rather than appended to.
        assert [:import_in_progress] == refused(import!(source, opts))

        heal(source)
        assert {:ok, %{ok: true} = report} = import!(source, opts, resume: true, batch_size: 1)
        assert Enum.any?(report.tables, & &1.resumed)

        assert [[nil]] =
                 Target.query!(pg, "SELECT to_regclass($1)::text", [Preflight.progress_table()])
      end)
    end

    test "a resume refuses when the SQLite file changed since the first run", %{source: source} do
      with_target(fn opts, pg ->
        build_source(source, pg)
        poison(source)
        assert {:error, {:copy_failed, _}} = import!(source, opts, batch_size: 1)

        heal(source)
        {:ok, conn} = Exqlite.Sqlite3.open(source)
        :ok = Exqlite.Sqlite3.execute(conn, "DELETE FROM dependencies")
        Exqlite.Sqlite3.close(conn)

        assert [:source_changed] == refused(import!(source, opts, resume: true))
      end)
    end

    test "--reset clears the partial import and starts over", %{source: source} do
      with_target(fn opts, pg ->
        build_source(source, pg)
        poison(source)
        assert {:error, {:copy_failed, _}} = import!(source, opts)

        heal(source)
        assert {:ok, %{ok: true}} = import!(source, opts, reset: true)
        assert [[count]] = Target.query!(pg, "SELECT count(*) FROM issues")
        assert count == sqlite_count(source, "issues")
      end)
    end

    test "--reset on a database with no partial import is refused", %{source: source} do
      with_target(fn opts, pg ->
        build_source(source, pg)
        assert [:nothing_to_reset] == refused(import!(source, opts, reset: true))
      end)
    end
  end
end
