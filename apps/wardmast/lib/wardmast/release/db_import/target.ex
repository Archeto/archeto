defmodule Wardmast.Release.DbImport.Target do
  @moduledoc """
  The Postgres side of the import (PG-8, bd-88j3e1): the connection, and what the
  migrated schema says about the tables to fill.

  The import is driven by the target's own catalogue, not by a hand-kept table
  list: the tables and columns, their types, `NOT NULL`, constant defaults,
  identity/serial columns and foreign keys are read from `pg_catalog`, so a
  resource added by a later migration is imported (and verified) without
  touching this code.
  """

  alias Wardmast.Release.DbImport.Convert

  @type column :: %{
          name: String.t(),
          num: integer(),
          type: Convert.type() | nil,
          pg_type: String.t(),
          not_null: boolean(),
          default_sql: String.t() | nil,
          identity: boolean(),
          sequence: String.t() | nil,
          default: {:ok, term()} | :none
        }

  @type table :: %{name: String.t(), columns: [column()]}
  @type fk :: %{
          name: String.t(),
          table: String.t(),
          columns: [String.t()],
          ref_table: String.t(),
          ref_columns: [String.t()]
        }

  @doc """
  Connect with `opts` (Postgrex options: `hostname`, `port`, `username`,
  `password`, `database`, `ssl`, ...). A single connection: the copy is
  sequential and the verification reads one table at a time.
  """
  @spec connect(keyword()) :: {:ok, pid()} | {:error, term()}
  def connect(opts) do
    opts =
      opts
      |> Keyword.take([
        :hostname,
        :port,
        :username,
        :password,
        :database,
        :ssl,
        :ssl_opts,
        :socket_dir,
        :parameters
      ])
      |> Keyword.merge(pool_size: 1, backoff_type: :stop)

    case Postgrex.start_link(opts) do
      {:ok, conn} ->
        case Postgrex.query(conn, "SELECT 1", []) do
          {:ok, _} -> {:ok, conn}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Run `sql` and return its rows, raising on an error."
  @spec query!(pid(), String.t(), list()) :: [list()]
  def query!(conn, sql, params \\ []) do
    %Postgrex.Result{rows: rows} = Postgrex.query!(conn, sql, params, timeout: :timer.minutes(30))
    rows
  end

  @doc "Quote `name` as a Postgres identifier."
  @spec quote_ident(String.t()) :: String.t()
  def quote_ident(name), do: ~s("#{String.replace(name, ~s("), ~s(""))}")

  @doc "The versions in the target's `schema_migrations` (`[]` when it does not exist)."
  @spec versions(pid()) :: [integer()]
  def versions(conn) do
    case Postgrex.query(conn, "SELECT version FROM schema_migrations ORDER BY version", []) do
      {:ok, %{rows: rows}} -> Enum.map(rows, fn [version] -> version end)
      {:error, _} -> []
    end
  end

  @columns_sql """
  SELECT c.relname, a.attnum, a.attname, format_type(a.atttypid, a.atttypmod), t.typname,
         a.attnotnull, pg_get_expr(d.adbin, d.adrelid), a.attidentity <> '',
         pg_get_serial_sequence(quote_ident(c.relname), a.attname)
  FROM pg_attribute a
  JOIN pg_class c ON c.oid = a.attrelid
  JOIN pg_namespace n ON n.oid = c.relnamespace
  JOIN pg_type t ON t.oid = a.atttypid
  LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
  WHERE n.nspname = current_schema() AND c.relkind = 'r' AND a.attnum > 0
    AND NOT a.attisdropped AND a.attgenerated = ''
  ORDER BY c.relname, a.attnum
  """

  @doc """
  Every table of the current schema with its columns. `schema_migrations` and
  `skip` (the importer's own progress table) are left out. Each column's constant
  default (see `constant_default/3`) is evaluated here.
  """
  @spec tables(pid(), [String.t()]) :: [table()]
  def tables(conn, skip \\ []) do
    conn
    |> query!(@columns_sql)
    |> Enum.group_by(fn [table | _] -> table end)
    |> Enum.reject(fn {name, _} -> name == "schema_migrations" or name in skip end)
    |> Enum.sort_by(fn {name, _} -> name end)
    |> Enum.map(fn {name, rows} -> %{name: name, columns: Enum.map(rows, &column(conn, &1))} end)
  end

  defp column(conn, [
         _table,
         num,
         name,
         pg_type,
         typname,
         not_null,
         default_sql,
         identity,
         sequence
       ]) do
    type =
      case Convert.type_from_udt(typname) do
        {:ok, type} -> type
        :error -> nil
      end

    %{
      name: name,
      num: num,
      type: type,
      pg_type: pg_type,
      not_null: not_null,
      default_sql: default_sql,
      identity: identity,
      sequence: sequence,
      default: constant_default(conn, default_sql, type)
    }
  end

  # A column default the importer may substitute for a NULL: evaluated twice, and
  # only if both evaluations agree (so `now()` and `uuid_generate_v7()` are not
  # constants) and it does not advance a sequence.
  defp constant_default(_conn, nil, _type), do: :none
  defp constant_default(_conn, _sql, nil), do: :none

  defp constant_default(conn, sql, _type) do
    if String.contains?(sql, "nextval(") do
      :none
    else
      with {:ok, %{rows: [[first]]}} <- Postgrex.query(conn, "SELECT #{sql}", []),
           {:ok, %{rows: [[second]]}} <- Postgrex.query(conn, "SELECT #{sql}", []),
           true <- first == second and not is_nil(first) do
        {:ok, first}
      else
        _ -> :none
      end
    end
  end

  @fks_sql """
  SELECT con.conname, con.conrelid::regclass::text, con.conkey, con.confrelid::regclass::text, con.confkey,
         con.conrelid, con.confrelid
  FROM pg_constraint con
  JOIN pg_namespace n ON n.oid = con.connamespace
  WHERE con.contype = 'f' AND n.nspname = current_schema()
  ORDER BY con.conrelid::regclass::text, con.conname
  """

  @doc "Every foreign key of the schema, with column names resolved."
  @spec foreign_keys(pid()) :: [fk()]
  def foreign_keys(conn) do
    names = attribute_names(conn)

    conn
    |> query!(@fks_sql)
    |> Enum.map(fn [name, table, key, ref_table, ref_key, rel_oid, ref_oid] ->
      %{
        name: name,
        table: unquote_regclass(table),
        columns: Enum.map(key, &Map.fetch!(names, {rel_oid, &1})),
        ref_table: unquote_regclass(ref_table),
        ref_columns: Enum.map(ref_key, &Map.fetch!(names, {ref_oid, &1}))
      }
    end)
  end

  defp attribute_names(conn) do
    "SELECT attrelid::oid, attnum, attname FROM pg_attribute WHERE attnum > 0 AND NOT attisdropped"
    |> then(&query!(conn, &1))
    |> Map.new(fn [rel, num, name] -> {{rel, num}, name} end)
  end

  # `regclass::text` quotes a name that needs it (and qualifies it outside the search path).
  defp unquote_regclass(name), do: name |> String.trim("\"") |> String.replace("\"\"", "\"")

  @doc "The tables ordered so every foreign key's parent comes before its child (ties alphabetical)."
  @spec dependency_order([table()], [fk()]) :: [table()]
  def dependency_order(tables, fks) do
    by_name = Map.new(tables, &{&1.name, &1})

    parents =
      Map.new(tables, fn %{name: name} ->
        {name,
         fks
         |> Enum.filter(&(&1.table == name and &1.ref_table != name))
         |> Enum.map(& &1.ref_table)
         |> Enum.uniq()}
      end)

    tables
    |> Enum.map(& &1.name)
    |> Enum.sort()
    |> Enum.reduce({[], MapSet.new()}, fn name, acc -> visit(name, parents, acc) end)
    |> elem(0)
    |> Enum.reverse()
    |> Enum.flat_map(&List.wrap(by_name[&1]))
  end

  defp visit(name, parents, {order, seen} = acc) do
    if MapSet.member?(seen, name) do
      acc
    else
      {order, seen} =
        parents
        |> Map.get(name, [])
        |> Enum.sort()
        |> Enum.reduce({order, MapSet.put(seen, name)}, fn parent, inner ->
          visit(parent, parents, inner)
        end)

      {[name | order], seen}
    end
  end
end
