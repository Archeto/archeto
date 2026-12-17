defmodule Wardmast.Release.DbImport.Source do
  @moduledoc """
  The SQLite side of the import (PG-8, bd-88j3e1): read-only access to the
  database file through Exqlite, and the checks that only the file can answer
  (is a server using it, is it intact, which migrations has it run).

  Nothing here writes to the file. Every connection but the lock probe is opened
  `:readonly`; the probe opens it read-write only to ask SQLite for the
  exclusive lock a stopped server leaves free (it writes nothing, and the
  file's WAL is not touched when no other connection exists).
  """

  alias Exqlite.Sqlite3
  alias Wardmast.DbEncryption
  alias Wardmast.Release.Backup

  @type conn :: Sqlite3.db()

  @doc "The file's state before it is opened: `:plaintext`, `:encrypted`, `:empty` or `:missing`."
  @spec file_state(String.t()) :: DbEncryption.file_state()
  def file_state(path), do: DbEncryption.file_state(path)

  @doc """
  `true` when another connection holds the database: SQLite will not grant the
  exclusive lock while a WAL-mode server (even an idle one) has it open. A
  failure to ask at all is reported as `{:error, reason}`.
  """
  @spec in_use?(String.t()) :: {:ok, boolean()} | {:error, term()}
  def in_use?(path) do
    case Sqlite3.open(path, mode: :readwrite) do
      {:ok, conn} ->
        try do
          probe_exclusive(conn)
        after
          Sqlite3.close(conn)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp probe_exclusive(conn) do
    with :ok <- Sqlite3.execute(conn, "PRAGMA busy_timeout = 250"),
         :ok <- Sqlite3.execute(conn, "PRAGMA locking_mode = EXCLUSIVE") do
      case query(conn, "SELECT count(*) FROM sqlite_master") do
        {:ok, _} -> {:ok, false}
        {:error, reason} -> busy_or_error(reason)
      end
    end
  end

  defp busy_or_error(reason) do
    if String.contains?(to_string(reason), ["locked", "busy"]),
      do: {:ok, true},
      else: {:error, reason}
  end

  @doc "`PRAGMA integrity_check` (`:ok` only on a lone `ok`), through `Wardmast.Release.Backup`."
  @spec integrity_check(String.t()) :: :ok | {:error, term()}
  def integrity_check(path), do: Backup.integrity_check(path, nil)

  @doc "Open `path` read-only."
  @spec open(String.t()) :: {:ok, conn()} | {:error, term()}
  def open(path), do: DbEncryption.open(path, :readonly, nil)

  @spec close(conn()) :: :ok
  def close(conn), do: Sqlite3.close(conn)

  @doc "Run `sql` with `params`; every row as a list."
  @spec query(conn(), String.t(), list()) :: {:ok, [list()]} | {:error, term()}
  def query(conn, sql, params \\ []) do
    with {:ok, stmt} <- Sqlite3.prepare(conn, sql) do
      try do
        with :ok <- Sqlite3.bind(stmt, params), do: Sqlite3.fetch_all(conn, stmt)
      after
        Sqlite3.release(conn, stmt)
      end
    end
  end

  @doc "Like `query/3`, raising on an error."
  @spec query!(conn(), String.t(), list()) :: [list()]
  def query!(conn, sql, params \\ []) do
    case query(conn, sql, params) do
      {:ok, rows} -> rows
      {:error, reason} -> raise "SQLite query failed: #{inspect(reason)} (#{sql})"
    end
  end

  @doc "The data tables of the file (no `sqlite_*`, no `schema_migrations`), sorted."
  @spec tables(conn()) :: [String.t()]
  def tables(conn) do
    conn
    |> query!(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' " <>
        "AND name != 'schema_migrations' ORDER BY name"
    )
    |> Enum.map(fn [name] -> name end)
  end

  @doc "The column names of `table`, in table order."
  @spec columns(conn(), String.t()) :: [String.t()]
  def columns(conn, table) do
    conn
    |> query!("SELECT name FROM pragma_table_info(?1)", [table])
    |> Enum.map(fn [name] -> name end)
  end

  @doc "The versions in the file's `schema_migrations`, or `[]` when the table does not exist."
  @spec versions(conn()) :: [integer()]
  def versions(conn) do
    case query(conn, "SELECT version FROM schema_migrations ORDER BY version") do
      {:ok, rows} -> Enum.map(rows, fn [version] -> version end)
      {:error, _} -> []
    end
  end

  @doc "`{row count, max rowid}` of `table` (`rowid` 0 for an empty one)."
  @spec stats(conn(), String.t()) :: {non_neg_integer(), non_neg_integer()}
  def stats(conn, table) do
    [[count, max_rowid]] =
      query!(conn, "SELECT count(*), coalesce(max(rowid), 0) FROM #{quote_ident(table)}")

    {count, max_rowid}
  end

  @doc "Whether `table` has a usable `rowid` (it is not a `WITHOUT ROWID` table)."
  @spec rowid?(conn(), String.t()) :: boolean()
  def rowid?(conn, table),
    do: match?({:ok, _}, query(conn, "SELECT rowid FROM #{quote_ident(table)} LIMIT 1"))

  @doc """
  Up to `limit` rows of `table` with `rowid > after_rowid`, in rowid order. Each
  row is `[rowid | values]`, the values in `columns` order.
  """
  @spec read_batch(conn(), String.t(), [String.t()], integer(), pos_integer()) :: [list()]
  def read_batch(conn, table, columns, after_rowid, limit) do
    select = Enum.map_join(columns, ", ", &quote_ident/1)

    query!(
      conn,
      "SELECT rowid, #{select} FROM #{quote_ident(table)} WHERE rowid > ?1 ORDER BY rowid LIMIT ?2",
      [after_rowid, limit]
    )
  end

  @doc "A SQLite identifier, quoted."
  @spec quote_ident(String.t()) :: String.t()
  def quote_ident(name), do: ~s("#{String.replace(name, ~s("), ~s(""))}")
end
