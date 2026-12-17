defmodule Wardmast.Release.DbImport.PreflightSourceTest do
  @moduledoc """
  The refusals that are decided from the SQLite file alone, so they run on either
  storage flavour and need no Postgres server (the ones that need it are in
  `DbImportTest`).
  """
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias Wardmast.DbFlavour
  alias Wardmast.Release.DbImport.Preflight
  alias Wardmast.Release.DbImport.Source
  alias Wardmast.Test.SqliteImportFixture

  setup do
    dir = Path.join(System.tmp_dir!(), "dbimport-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, tmp_dir: dir}
  end

  defp checks({:error, failures}), do: Enum.map(failures, & &1.check)

  describe "the SQLite flavour" do
    test "refuses: the import needs the Postgres build", %{tmp_dir: dir} do
      path = Path.join(dir, "a.sqlite3")
      SqliteImportFixture.create_schema(path)
      assert [:flavour] == checks(Preflight.run(path, nil, flavour: :sqlite))
    end

    test "DbFlavour.require_postgres/2 names the operation" do
      assert :ok = DbFlavour.require_postgres("x", :postgres)

      assert {:error, {:sqlite_flavour, message}} =
               DbFlavour.require_postgres("The import", :sqlite)

      assert message =~ "The import is Postgres-only"
    end
  end

  describe "the file" do
    test "a missing file is refused", %{tmp_dir: dir} do
      assert [:source_missing] ==
               checks(Preflight.run(Path.join(dir, "none.sqlite3"), nil, flavour: :postgres))
    end

    test "an empty file is refused", %{tmp_dir: dir} do
      path = Path.join(dir, "empty.sqlite3")
      File.write!(path, "")
      assert [:source_empty] == checks(Preflight.run(path, nil, flavour: :postgres))
    end

    test "a SQLCipher file (no plain SQLite header) is refused, saying how to decrypt it", %{
      tmp_dir: dir
    } do
      path = Path.join(dir, "cipher.sqlite3")
      File.write!(path, :crypto.strong_rand_bytes(8192))

      assert {:error, [%{check: :sqlcipher, message: message}]} =
               Preflight.run(path, nil, flavour: :postgres)

      assert message =~ "DbEncrypt"
    end
  end

  describe "Source.in_use?/1" do
    test "is true while another connection has the database open, false once it is closed", %{
      tmp_dir: dir
    } do
      path = Path.join(dir, "live.sqlite3")
      SqliteImportFixture.create_schema(path)

      {:ok, server} = Sqlite3.open(path)
      :ok = Sqlite3.execute(server, "PRAGMA journal_mode = WAL")
      {:ok, _} = Source.query(server, "SELECT count(*) FROM sqlite_master")

      assert {:ok, true} = Source.in_use?(path)

      Sqlite3.close(server)
      assert {:ok, false} = Source.in_use?(path)
    end
  end

  describe "the schema fixture" do
    test "carries every legacy migration version and matches the frozen history", %{tmp_dir: dir} do
      path = Path.join(dir, "head.sqlite3")
      SqliteImportFixture.create_schema(path)
      {:ok, conn} = Source.open(path)

      assert Source.versions(conn) == Preflight.expected_versions(:sqlite)
      assert "issues" in Source.tables(conn)
      Source.close(conn)
    end
  end
end
