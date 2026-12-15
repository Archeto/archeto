defmodule Wardmast.Repo do
  @moduledoc """
  Wardmast's repo, on the build's storage flavour (`Wardmast.Resource.Storage`):
  an `AshSqlite.Repo` in the default build, an `AshPostgres.Repo` in a
  `WARDMAST_DB_ADAPTER=postgres` one. `adapter_flavour/0` says which.

  The SQLite repo's `init/2` adds the SQLCipher key, refuses a 0-byte database
  file and creates a missing one. None of that applies to Postgres, whose repo
  keeps `AshPostgres.Repo`'s own `init/2`.
  """
  use Wardmast.Repo.Flavour, otp_app: :wardmast

  # Each flavour's own callbacks, picked while this module compiles: the other
  # flavour's never exist in the build.
  if Wardmast.Resource.Storage.flavour() == :postgres do
    # Don't open unnecessary transactions — will default to false in Ash 4.0
    @impl true
    def prefer_transaction?, do: false

    # `ash-functions` (`ash_raise_error`, `uuid_generate_v7`, ...) backs Ash's
    # atomic updates and validations.
    @impl true
    def installed_extensions, do: ["ash-functions"]

    @impl true
    def min_pg_version, do: %Version{major: 16, minor: 0, patch: 0}
  else
    # Don't open unnecessary transactions — will default to false in Ash 4.0
    def prefer_transaction?, do: false

    # Matches the SQLite version bundled by exqlite.
    @impl true
    def min_sqlite_version, do: %Version{major: 3, minor: 55, patch: 0}

    @impl true
    def init(_type, config) do
      db_path = Keyword.get(config, :database, "")

      # BND-8: with WARDMAST_DB_KEY set, add the SQLCipher key to the connection
      # options (and refuse to boot on a key/file/NIF mismatch). A no-op, and the
      # database stays plain SQLite, when no key is configured.
      config = Wardmast.DbEncryption.prepare_config!(config)

      # Guard: a 0-byte file at the DB path means the path was created as an
      # empty placeholder (e.g. ~/.wardmast/arbiter.sqlite3 before T7 cutover).
      # Booting against it would silently wipe all data. Fail loudly instead.
      if db_path != "" and File.exists?(db_path) and File.stat!(db_path).size == 0 do
        raise """
        Wardmast.Repo: refusing to boot — DB file exists but is empty (0 bytes).

          Path: #{db_path}

        This usually means DATABASE_PATH points at the pre-cutover placeholder.
        Set DATABASE_PATH to the live database path and restart, or run the T7
        DB-copy cutover before starting the server.
        """
      end

      # A path that does not exist yet: create and initialize it once, here,
      # on a single connection, before the pool starts. Otherwise several pool
      # connections race to create the file ("database is locked") and the
      # empty-file guard above trips on the half-created file at the restart.
      if is_binary(db_path) and db_path != "" and db_path != ":memory:" and
           not File.exists?(db_path) do
        create_database!(db_path, Keyword.get(config, :key))
      end

      {:ok, config}
    end

    defp create_database!(db_path, key) do
      File.mkdir_p!(Path.dirname(db_path))
      {:ok, conn} = Exqlite.Sqlite3.open(db_path)

      try do
        # `PRAGMA key` has to be the connection's first statement.
        if key, do: :ok = Exqlite.Sqlite3.execute(conn, "PRAGMA key = #{key}")
        # WAL mode writes the header page, so the file is non-empty on disk.
        :ok = Exqlite.Sqlite3.execute(conn, "PRAGMA journal_mode=WAL")
      after
        Exqlite.Sqlite3.close(conn)
      end
    end
  end
end
