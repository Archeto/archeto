defmodule Wardmast.Migrations.SchemaEquivalenceTest do
  @moduledoc """
  The migrated database says the same as the resources (bd-6qgvtd): for every
  stored Ash resource, the table has exactly the columns its attributes name,
  and its explicitly named indexes exist.

  It runs on whichever flavour the build is. On Postgres that is the proof the
  generated baseline (`priv/repo/migrations_postgres/`) matches the resources:
  columns, `NOT NULL`, and the column type each attribute's storage type
  implies, read from `information_schema`. On SQLite, which has no declared
  types worth comparing, it checks the column sets, which pins the frozen
  legacy history to the resources the same way.

  What the database has that no resource declares is listed in
  `database_only/1`, with the reason.
  """
  use Wardmast.DataCase, async: true

  alias Wardmast.Repo

  # Postgres storage type (`Ash.Type.storage_type/2`) => `information_schema`
  # `data_type`.
  @pg_types %{
    string: "text",
    text: "text",
    uuid: "uuid",
    integer: "bigint",
    bigint: "bigint",
    smallint: "smallint",
    boolean: "boolean",
    float: "double precision",
    decimal: "numeric",
    date: "date",
    time: "time without time zone",
    time_usec: "time without time zone",
    utc_datetime: "timestamp without time zone",
    utc_datetime_usec: "timestamp without time zone",
    naive_datetime: "timestamp without time zone",
    naive_datetime_usec: "timestamp without time zone",
    map: "jsonb",
    binary: "bytea"
  }

  # Columns the database carries that no resource attribute names, per table:
  # none today. (`ticket_transitions.seq`, the Postgres stand-in for `rowid`,
  # is the `seq` attribute there.) Add a clause per table, with the reason.
  # A function rather than an empty map attribute so the type checker does
  # not flag the lookup.
  defp database_only(_table), do: []

  # Plain Ecto schemas on their own tables (not Ash resources): the columns
  # must match their fields.
  @ecto_schemas [
    Wardmast.Preview.Lease,
    Wardmast.Attachments.Attachment,
    Wardmast.Screenshots.CaptureRecord
  ]

  # Indexes the resources do not declare; the baseline (and the SQLite
  # history) creates them by hand.
  @hand_written_indexes ~w(
    system_alerts_one_active_per_kind_key
    installation_settings_singleton_index
    node_events_node_id_at_index
    worker_runs_node_id_index
    ticket_attachments_task_id_inserted_at_index
  )

  # Tables with no resource.
  @tables_without_resource ["schema_migrations"]

  defp resources do
    :wardmast
    |> Application.fetch_env!(:ash_domains)
    |> Enum.flat_map(&Ash.Domain.Info.resources/1)
    |> Enum.uniq()
    |> Enum.filter(
      &(Ash.DataLayer.data_layer(&1) in [AshPostgres.DataLayer, AshSqlite.DataLayer])
    )
  end

  defp info(resource), do: Module.concat(Ash.DataLayer.data_layer(resource), Info)
  defp table(resource), do: info(resource).table(resource)

  defp stored_attributes(resource) do
    resource
    |> Ash.Resource.Info.attributes()
    |> Enum.map(fn attr -> {to_string(Map.get(attr, :source) || attr.name), attr} end)
  end

  # Per flavour, as lookups rather than a `case`: the type checker knows
  # `adapter_flavour/0` is one constant per build.
  @columns_sql %{
    postgres: """
    SELECT column_name, data_type, is_nullable = 'YES'
    FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = $1
    """,
    sqlite: ~s|SELECT name, type, "notnull" = 0 FROM pragma_table_info(?)|
  }

  @tables_sql %{
    postgres: "SELECT table_name FROM information_schema.tables WHERE table_schema = 'public'",
    sqlite: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"
  }

  @indexes_sql %{
    postgres: "SELECT indexname FROM pg_indexes WHERE schemaname = 'public'",
    sqlite: "SELECT name FROM sqlite_master WHERE type = 'index'"
  }

  defp database_columns(table) do
    %{rows: rows} = Repo.query!(Map.fetch!(@columns_sql, Repo.adapter_flavour()), [table])
    Map.new(rows, fn [name, type, nullable?] -> {name, {type, nullable? in [true, 1]}} end)
  end

  test "there are stored resources to compare" do
    assert length(resources()) > 40
  end

  test "every stored resource's table has exactly its attributes' columns" do
    problems =
      for resource <- resources(), table = table(resource), reduce: [] do
        acc ->
          expected = resource |> stored_attributes() |> Enum.map(&elem(&1, 0))
          actual = table |> database_columns() |> Map.keys()
          allowed = expected ++ database_only(table)
          only_db = actual -- allowed
          missing = expected -- actual

          acc ++
            for {kind, cols} <- [missing: missing, database_only: only_db], cols != [] do
              {table, kind, Enum.sort(cols)}
            end
      end

    assert problems == []
  end

  test "every plain Ecto schema's table has exactly its fields' columns" do
    for schema <- @ecto_schemas do
      expected =
        schema.__schema__(:fields)
        |> Enum.map(&to_string(schema.__schema__(:field_source, &1)))
        |> Enum.sort()

      actual = schema.__schema__(:source) |> database_columns() |> Map.keys() |> Enum.sort()
      assert actual == expected, "#{inspect(schema)}: #{inspect(actual)} != #{inspect(expected)}"
    end
  end

  test "the indexes resources name, and the hand-written ones, exist" do
    %{rows: rows} = Repo.query!(Map.fetch!(@indexes_sql, Repo.adapter_flavour()))
    existing = rows |> List.flatten() |> MapSet.new()

    named =
      for resource <- resources(),
          index <- info(resource).custom_indexes(resource),
          is_binary(index.name),
          do: index.name

    missing = Enum.reject(named ++ @hand_written_indexes, &MapSet.member?(existing, &1))
    assert missing == []
    assert length(named) >= 5
  end

  test "no table exists without a resource" do
    %{rows: rows} = Repo.query!(Map.fetch!(@tables_sql, Repo.adapter_flavour()))
    tables = List.flatten(rows)

    expected =
      Enum.map(resources(), &table/1) ++
        Enum.map(@ecto_schemas, & &1.__schema__(:source)) ++ @tables_without_resource

    assert Enum.sort(tables -- expected) == []
    assert Enum.sort(expected -- tables) == []
  end

  describe "on Postgres" do
    @describetag :postgres_flavour

    test "NOT NULL and column types follow the attributes" do
      problems =
        for resource <- resources(),
            table = table(resource),
            columns = database_columns(table),
            {name, attr} <- stored_attributes(resource),
            {type, nullable?} = Map.get(columns, name, {nil, nil}),
            type != nil,
            problem <- column_problems(attr, type, nullable?),
            do: {table, name, problem}

      assert problems == []
    end

    defp column_problems(attr, type, nullable?) do
      storage = Ash.Type.storage_type(attr.type, attr.constraints)

      expected_type =
        case storage do
          {:array, _} -> "ARRAY"
          other -> Map.get(@pg_types, other, {:unmapped_storage_type, other})
        end

      expected_nullable? = attr.allow_nil? and not attr.primary_key?

      List.flatten([
        if(type != expected_type, do: [{:type, type, expected_type}], else: []),
        if(nullable? != expected_nullable?,
          do: [{:nullable, nullable?, expected_nullable?}],
          else: []
        )
      ])
    end
  end
end
