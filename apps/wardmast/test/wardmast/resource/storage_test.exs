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
      assert info.repo(PostgresWidget) == Wardmast.Repo
      assert references(info, PostgresWidget) == @declared_references
      assert indexes(info, PostgresWidget) == @declared_indexes
    end

    test "expands to an AshSqlite `sqlite` section: table, repo, references and custom_indexes" do
      info = AshSqlite.DataLayer.Info

      assert Ash.DataLayer.data_layer(SqliteWidget) == AshSqlite.DataLayer
      assert info.table(SqliteWidget) == "storage_spike_widgets"
      assert info.repo(SqliteWidget) == Wardmast.Repo
      assert references(info, SqliteWidget) == @declared_references
      assert indexes(info, SqliteWidget) == @declared_indexes
    end

    test "maps each flavour to its data layer" do
      assert Storage.data_layer(:sqlite) == AshSqlite.DataLayer
      assert Storage.data_layer(:postgres) == AshPostgres.DataLayer
      assert Storage.data_layer() == Storage.data_layer(Storage.flavour())
    end
  end
end
