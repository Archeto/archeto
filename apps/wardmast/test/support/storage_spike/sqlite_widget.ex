defmodule Wardmast.Test.StorageSpike.SqliteWidget do
  @moduledoc """
  The storage-shim spike fixture (bd-ikxop3) on `AshSqlite.DataLayer`, in
  every build: `Wardmast.Resource.Storage.section/3` is the expansion
  `storage/2` uses, so compiling this proves the `sqlite` half of the shim,
  `references` and `custom_indexes` included. Its twin on the other data layer
  declares the same block, and `Wardmast.Resource.StorageTest` compares the
  two. Its repo is its own `SqliteRepo`; it is in no domain and never queried.
  """
  use Ash.Resource, domain: nil, data_layer: AshSqlite.DataLayer

  alias Wardmast.Test.StorageSpike.SqliteRepo
  require Wardmast.Resource.Storage

  Wardmast.Resource.Storage.section :sqlite, "storage_spike_widgets", repo: SqliteRepo do
    references do
      reference :parent, on_delete: :delete
    end

    custom_indexes do
      index [:name],
        unique: true,
        where: "name IS NOT NULL",
        name: "storage_spike_widgets_live_name_index"

      index [:parent_id, :name]
    end
  end

  attributes do
    uuid_primary_key :id
    attribute :name, :string, public?: true
  end

  relationships do
    belongs_to :parent, __MODULE__, public?: true
  end
end
