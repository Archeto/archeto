defmodule Wardmast.Resource.StorageTest do
  @moduledoc """
  The storage build flavour (bd-ikxop3).

  An Ash resource's data layer is fixed when it compiles, so Postgres support is
  a build flavour: `Wardmast.Resource.Storage` reads `config :wardmast,
  :db_adapter` once, at compile time, and every resource's `storage "table" do
  ... end` expands to that flavour's `sqlite do ... end` or `postgres do ...
  end`.

  The spike half of this suite reads the two fixtures in
  `test/support/storage_spike/`: one resource per data layer, each compiled
  through the very expansion `storage/2` uses with the same `references` and
  `custom_indexes`, so the default (SQLite) build proves the Postgres expansion
  too.
  """
  use ExUnit.Case, async: true

  alias Wardmast.Resource.Storage
  alias Wardmast.Test.StorageSpike.PostgresWidget
  alias Wardmast.Test.StorageSpike.SqliteWidget

  # Spark keeps the source location on every entity, and the data layers differ
  # on atom vs string index fields: compare only what was declared.
  defp references(info, resource) do
    for ref <- info.references(resource), do: {ref.relationship, ref.on_delete}
  end

  defp indexes(info, resource) do
    for index <- info.custom_indexes(resource),
        do: {Enum.map(index.fields, &to_string/1), index.unique, index.where, index.name}
  end

  @declared_references [{:parent, :delete}]
  @declared_indexes [
    {["name"], true, "name IS NOT NULL", "storage_spike_widgets_live_name_index"},
    {["parent_id", "name"], false, nil, nil}
  ]

  describe "the storage shim (the spike)" do
    test "expands to an AshPostgres `postgres` section: table, repo, references and custom_indexes" do
      info = AshPostgres.DataLayer.Info

      assert Ash.DataLayer.data_layer(PostgresWidget) == AshPostgres.DataLayer
      assert info.table(PostgresWidget) == "storage_spike_widgets"
      assert info.repo(PostgresWidget) == Wardmast.Test.StorageSpike.PostgresRepo
      assert references(info, PostgresWidget) == @declared_references
      assert indexes(info, PostgresWidget) == @declared_indexes
    end

    test "expands to an AshSqlite `sqlite` section: table, repo, references and custom_indexes" do
      info = AshSqlite.DataLayer.Info

      assert Ash.DataLayer.data_layer(SqliteWidget) == AshSqlite.DataLayer
      assert info.table(SqliteWidget) == "storage_spike_widgets"
      assert info.repo(SqliteWidget) == Wardmast.Test.StorageSpike.SqliteRepo
      assert references(info, SqliteWidget) == @declared_references
      assert indexes(info, SqliteWidget) == @declared_indexes
    end

    test "maps each flavour to its data layer" do
      assert Storage.data_layer(:sqlite) == AshSqlite.DataLayer
      assert Storage.data_layer(:postgres) == AshPostgres.DataLayer
      assert Storage.data_layer() == Storage.data_layer(Storage.flavour())
    end
  end

  @repo_root Path.expand("../../../../..", __DIR__)

  defp domain_resources do
    :wardmast
    |> Application.fetch_env!(:ash_domains)
    |> Enum.flat_map(&Ash.Domain.Info.resources/1)
    |> Enum.uniq()
  end

  # AshPaperTrail writes each `*.Version` resource itself, on its source
  # resource's data layer and repo; every other resource is hand-written.
  defp hand_written(resources) do
    versions =
      for resource <- resources,
          AshPaperTrail.Resource in Spark.extensions(resource),
          do: AshPaperTrail.Resource.Info.version_resource(resource)

    resources -- versions
  end

  # A map, not a `case`: the type checker knows `Storage.flavour/0` is one
  # constant per build and warns that the other flavour's clause never matches.
  @info %{sqlite: AshSqlite.DataLayer.Info, postgres: AshPostgres.DataLayer.Info}

  defp repo(resource), do: Map.fetch!(@info, Storage.flavour()).repo(resource)

  describe "the resources" do
    test "every resource in the :wardmast domains is on this build's data layer, in Wardmast.Repo" do
      resources = domain_resources()
      assert resources != []

      for resource <- resources do
        assert Ash.DataLayer.data_layer(resource) == Storage.data_layer(),
               "#{inspect(resource)} is on #{inspect(Ash.DataLayer.data_layer(resource))}"

        assert repo(resource) == Wardmast.Repo
        assert is_binary(Ash.DataLayer.source(resource))
      end
    end

    test "every hand-written resource is `use Wardmast.Resource` with a `storage` block" do
      offenders =
        for resource <- hand_written(domain_resources()),
            source = File.read!(to_string(resource.module_info(:compile)[:source])),
            not (source =~ ~r/^  use Wardmast\.Resource\b/m and
                   source =~ ~s(storage "#{Ash.DataLayer.source(resource)}")),
            do: resource

      assert offenders == [],
             "not declared through the storage shim: #{inspect(offenders)}"
    end

    test "no lib module but the shim names a data layer or opens its section" do
      shim = Path.join(@repo_root, "apps/wardmast/lib/wardmast/resource/storage.ex")

      offenders =
        for file <- Path.wildcard(Path.join(@repo_root, "apps/*/lib/**/*.ex")),
            file != shim,
            {line, number} <- file |> File.read!() |> String.split("\n") |> Enum.with_index(1),
            line =~ ~r/data_layer:\s*Ash(Sqlite|Postgres)\.DataLayer|^\s*(sqlite|postgres) do\s*$/,
            do: "#{Path.relative_to(file, @repo_root)}:#{number}: #{String.trim(line)}"

      assert offenders == []
    end

    test "use Wardmast.Resource refuses an explicit :data_layer, which is the build flavour's" do
      assert_raise ArgumentError, ~r/data_layer/, fn ->
        Code.compile_quoted(
          quote do
            defmodule Wardmast.Resource.StorageTest.ExplicitDataLayer do
              use Wardmast.Resource, domain: nil, data_layer: Ash.DataLayer.Ets
            end
          end
        )
      end
    end

    test "storage takes only a table and a block: a resource cannot pick its repo" do
      assert_raise ArgumentError, ~r/optional do-block/, fn ->
        Code.compile_quoted(
          quote do
            defmodule Wardmast.Resource.StorageTest.ExplicitRepo do
              use Wardmast.Resource, domain: nil

              storage "explicit_repos", repo: Wardmast.Test.StorageSpike.SqliteRepo
            end
          end
        )
      end
    end
  end
end
