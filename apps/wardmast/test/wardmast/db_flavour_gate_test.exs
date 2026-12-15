defmodule Wardmast.DbFlavourGateTest do
  # PG-7 (bd-c9uk4e): the SQLite-only operations are skipped or refused on the
  # Postgres flavour. The flavour is a compile-time constant of the build, so
  # each operation takes a `:flavour` option the tests set to `:postgres`.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Wardmast.Boot.Optimize
  alias Wardmast.DbEncryption
  alias Wardmast.DbFlavour
  alias Wardmast.Release.Backup
  alias Wardmast.Release.DbEncrypt
  alias Wardmast.Repo.OptimizeSweeper

  describe "DbFlavour" do
    test "sqlite? follows the flavour" do
      assert DbFlavour.sqlite?(:sqlite)
      refute DbFlavour.sqlite?(:postgres)
    end

    test "require_sqlite/2 names the operation and points at Postgres tooling" do
      assert DbFlavour.require_sqlite("database backup", :sqlite) == :ok

      assert {:error, {:postgres_flavour, msg}} =
               DbFlavour.require_sqlite("database backup", :postgres)

      assert msg =~ "database backup"
      assert msg =~ "Postgres"
      assert msg =~ "pg_dump"
    end
  end

  describe "PRAGMA optimize" do
    test "Boot.Optimize.run/1 is a no-op on postgres" do
      Logger.put_module_level(Optimize, :info)
      on_exit(fn -> Logger.delete_module_level(Optimize) end)

      log = capture_log(fn -> assert Optimize.run(flavour: :postgres) == :ok end)
      assert log =~ "Postgres"
      refute log =~ "PRAGMA optimize ran"
    end

    test "the sweeper does not run PRAGMA optimize on postgres" do
      Logger.put_module_level(Optimize, :info)
      on_exit(fn -> Logger.delete_module_level(Optimize) end)

      pid =
        start_supervised!(
          {OptimizeSweeper,
           name: nil, enabled: false, primary?: fn -> true end, flavour: :postgres}
        )

      log = capture_log(fn -> assert OptimizeSweeper.sweep_now(pid) == :ok end)
      refute log =~ "PRAGMA optimize ran"
    end
  end

  describe "SQLCipher / WARDMAST_DB_KEY" do
    test "DbEncryption.check_flavour/1 refuses a key on postgres" do
      assert DbEncryption.check_flavour(:sqlite) == :ok
      assert {:error, {:postgres_flavour, msg}} = DbEncryption.check_flavour(:postgres)
      assert msg =~ "WARDMAST_DB_KEY"
    end

    test "encrypt/rekey/decrypt refuse on postgres" do
      for op <- [:encrypt, :rekey, :decrypt] do
        assert {:error, {:postgres_flavour, msg}} =
                 apply(DbEncrypt, op, [[flavour: :postgres, database: "/nonexistent"]])

        assert msg =~ "SQLCipher"
      end
    end
  end

  describe "Release.Backup" do
    test "take/4 refuses on postgres and writes nothing" do
      dest = Path.join(System.tmp_dir!(), "pg7-#{System.unique_integer([:positive])}.sqlite3")

      assert {:error, {:postgres_flavour, msg}} =
               Backup.take("/nonexistent", dest, nil, flavour: :postgres)

      assert msg =~ "pg_dump"
      refute File.exists?(dest)
    end
  end
end
