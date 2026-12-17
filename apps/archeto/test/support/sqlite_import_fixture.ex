defmodule Archeto.Test.SqliteImportFixture do
  @moduledoc """
  A SQLite database at head, with rows in every table, for the SQLite -> Postgres
  import tests (PG-8, bd-88j3e1).

  The SQLite migration history cannot be replayed from a Postgres build (its
  migrations call the SQLite `Archeto.Repo` directly), so the schema comes from
  `test/fixtures/db_import/sqlite_head_schema.json`: the frozen history
  (`priv/repo/migrations`, version H) as `sqlite_master` DDL. The versions are every
  migration file the SQLite flavour runs (`Paths.for_flavour(:sqlite)`): the frozen
  history's and `priv/repo/migrations_common`'s. The common migrations so far change
  data, not the schema (R2's module-name backfill); one that changes the schema must
  bring its DDL into the JSON as well.

  `fill/3` is driven by the *Postgres* column types (what the importer converts to),
  so it covers every table and column of the schema, including ones added after this
  file was written: two rows per table, the second with NULLs wherever SQLite allows
  them, unicode text, nested JSON, microsecond timestamps, 0/1 booleans, and real Cloak
  ciphertext in every `bytea` column. A foreign key points at a real parent row.
  """

  alias Exqlite.Sqlite3
  alias Archeto.Migrations.Paths
  alias Archeto.Release.DbImport.Source
  alias Archeto.Release.DbImport.Target

  @schema Path.expand("../fixtures/db_import/sqlite_head_schema.json", __DIR__)

  @doc "Create `path`: the head schema, `schema_migrations`, no data."
  @spec create_schema(String.t()) :: :ok
  def create_schema(path) do
    File.rm(path)
    {:ok, conn} = Sqlite3.open(path)
    :ok = Sqlite3.execute(conn, "PRAGMA journal_mode = WAL")

    %{"statements" => statements} = @schema |> File.read!() |> Jason.decode!()
    Enum.each(statements, &(:ok = Sqlite3.execute(conn, &1)))

    :ok =
      Sqlite3.execute(
        conn,
        "CREATE TABLE IF NOT EXISTS schema_migrations (version INTEGER PRIMARY KEY, inserted_at TEXT)"
      )

    for version <- Enum.flat_map(Paths.for_flavour(:sqlite), &migration_versions/1) do
      :ok =
        Sqlite3.execute(
          conn,
          "INSERT INTO schema_migrations (version, inserted_at) VALUES (#{version}, '2026-12-11T20:00:00')"
        )
    end

    Sqlite3.close(conn)
    :ok
  end

  @doc "The versions of the migration files in `dir`."
  @spec migration_versions(String.t()) :: [integer()]
  def migration_versions(dir) do
    dir
    |> Path.join("*.exs")
    |> Path.wildcard()
    |> Enum.map(fn file ->
      file |> Path.basename() |> String.split("_", parts: 2) |> hd() |> String.to_integer()
    end)
    |> Enum.sort()
  end

  @doc """
  Fill every table of `tables` (`Target.tables/2`, parents first by `fks`) with two rows.
  Returns `%{table => [row_map]}` of what was inserted.
  """
  @spec fill(String.t(), [Target.table()], [Target.fk()]) :: %{String.t() => [map()]}
  def fill(path, tables, fks) do
    {:ok, conn} = Sqlite3.open(path)
    :ok = Sqlite3.execute(conn, "PRAGMA foreign_keys = OFF")

    try do
      tables
      |> Target.dependency_order(fks)
      |> Enum.reduce(%{}, fn table, inserted ->
        Map.put(inserted, table.name, fill_table(conn, table, fks, inserted))
      end)
    after
      Sqlite3.close(conn)
    end
  end

  defp fill_table(conn, table, fks, inserted) do
    sqlite_columns = sqlite_columns(conn, table.name)

    fk_columns =
      for fk <- fks, fk.table == table.name, name <- fk.columns, into: %{}, do: {name, fk}

    for index <- 1..2, reduce: [] do
      rows ->
        row =
          for column <- table.columns, Map.has_key?(sqlite_columns, column.name), into: %{} do
            {column.name,
             value(
               table.name,
               column,
               sqlite_columns[column.name],
               index,
               fk_columns[column.name],
               inserted,
               rows
             )}
          end

        case insert(conn, table.name, row) do
          :ok -> rows ++ [row]
          :error -> rows
        end
    end
  end

  defp sqlite_columns(conn, table) do
    conn
    |> Source.query!("SELECT name, \"notnull\", pk FROM pragma_table_info(?1)", [table])
    |> Map.new(fn [name, notnull, pk] -> {name, %{notnull: notnull == 1, pk: pk > 0}} end)
  end

  # ---- values ------------------------------------------------------------------------

  # A foreign key: the parent's row of the same index (the first for a one-row parent).
  # A self-reference points at the table's own first row, and is NULL on the first.
  defp value(table, column, sqlite, index, %{} = fk, inserted, own_rows) do
    parent_column = fk.ref_columns |> Enum.at(Enum.find_index(fk.columns, &(&1 == column.name)))

    cond do
      fk.ref_table == table and own_rows == [] -> nil
      fk.ref_table == table -> own_rows |> hd() |> Map.fetch!(parent_column)
      true -> parent_value(inserted, fk.ref_table, parent_column, index, column, sqlite)
    end
  end

  defp value(table, column, sqlite, index, nil, _inserted, _rows) do
    if index == 2 and not sqlite.notnull and not sqlite.pk and column.name != "id",
      do: nil,
      else: scalar(table, column, index)
  end

  defp parent_value(inserted, ref_table, parent_column, index, column, sqlite) do
    case Map.get(inserted, ref_table, []) do
      [] ->
        if sqlite.notnull or column.not_null,
          do: raise("no parent rows in #{ref_table}"),
          else: nil

      rows ->
        rows |> Enum.at(index - 1, hd(rows)) |> Map.fetch!(parent_column)
    end
  end

  defp scalar(table, %{type: type} = column, index) do
    case Map.fetch(enum_values(), {table, column.name}) do
      {:ok, values} -> enum_value(values, type, index)
      :error -> scalar_value(table, type, column, index)
    end
  end

  # An Ash atom/enum attribute must hold one of its values, or the resource cannot load the row.
  defp enum_value(values, {:array, _}, index),
    do: Jason.encode!([to_string(Enum.at(values, index - 1, hd(values)))])

  defp enum_value(values, _type, index), do: to_string(Enum.at(values, index - 1, hd(values)))

  # `{table, column}` => the allowed values, from every Ash resource's attributes.
  defp enum_values do
    :archeto
    |> Application.fetch_env!(:ash_domains)
    |> Enum.flat_map(&Ash.Domain.Info.resources/1)
    |> Enum.uniq()
    |> Enum.filter(&(Ash.DataLayer.data_layer(&1) == AshPostgres.DataLayer))
    |> Enum.flat_map(fn resource ->
      table = AshPostgres.DataLayer.Info.table(resource)

      for attribute <- Ash.Resource.Info.attributes(resource),
          values = allowed_values(attribute.type, attribute.constraints),
          values != [],
          into: [],
          do: {{table, to_string(Map.get(attribute, :source) || attribute.name)}, values}
    end)
    |> Map.new()
  end

  defp allowed_values({:array, inner}, constraints),
    do: allowed_values(inner, Keyword.get(constraints, :items, []))

  defp allowed_values(type, constraints) do
    cond do
      type == Ash.Type.Atom -> Keyword.get(constraints, :one_of, [])
      is_atom(type) and function_exported?(type, :values, 0) -> type.values()
      true -> []
    end
  end

  defp scalar_value(table, type, column, index) do
    case type do
      {:array, element} -> array_value(element, index)
      :bytea -> {:blob, ciphertext(column.name, index)}
      type when type in [:timestamp, :timestamptz] -> timestamp(column, index)
      :integer -> integer(table, column, index)
      :json -> json(index)
      :text -> "#{table}.#{column.name} #{index} é✓ \"quoted\" 'single'"
      other -> plain_value(other, index)
    end
  end

  defp plain_value(:uuid, _index), do: Ecto.UUID.generate()
  defp plain_value(:boolean, index), do: index - 1
  defp plain_value(:float, index), do: 1.5 * index
  defp plain_value(:numeric, index), do: "#{index}.25"

  defp array_value(:json, index),
    do: Jason.encode!([%{"k" => index, "u" => "é✓"}, %{"nested" => [index, 2.5, nil]}])

  defp array_value(:text, index), do: Jason.encode!(["a#{index}", "é✓", "c"])
  defp array_value(_element, _index), do: Jason.encode!([])

  # A `timestamp(0)` column (Ash `:utc_datetime`) holds whole seconds; rounding a
  # fraction into it would change the value, which the import's verification refuses.
  defp timestamp(%{pg_type: pg_type}, index) do
    if String.contains?(pg_type, "(0)"),
      do: "2026-03-0#{index}T05:06:07",
      else: "2026-03-0#{index}T05:06:07.12345#{index}"
  end

  # Small non-negative values: they sit under every CHECK the schema has (priority 0..4).
  defp integer(_table, _column, index), do: index

  defp json(index),
    do:
      Jason.encode!(%{
        "k" => "v#{index}",
        "n" => [1, 2.5, %{"u" => "é✓"}],
        "b" => index == 1,
        "z" => nil
      })

  # AshCloak columns hold the base64 of a Cloak envelope; the settings passwords hold the
  # envelope itself. Both decrypt with the test vault's key.
  defp ciphertext(name, index) do
    envelope = Archeto.Vault.encrypt!("secret #{name} #{index}")
    if String.starts_with?(name, "nodes_registry"), do: envelope, else: Base.encode64(envelope)
  end

  # ---- writing -------------------------------------------------------------------------

  defp insert(conn, table, row) do
    names = row |> Map.keys() |> Enum.sort()

    sql =
      "INSERT INTO #{Source.quote_ident(table)} (#{Enum.map_join(names, ", ", &Source.quote_ident/1)}) VALUES (#{Enum.map_join(1..length(names)//1, ", ", &"?#{&1}")})"

    params = Enum.map(names, &Map.fetch!(row, &1))

    case Sqlite3.prepare(conn, sql) do
      {:ok, stmt} ->
        try do
          with :ok <- Sqlite3.bind(stmt, params),
               :done <- Sqlite3.step(conn, stmt) do
            :ok
          else
            _ -> :error
          end
        after
          Sqlite3.release(conn, stmt)
        end

      _ ->
        :error
    end
  end
end
