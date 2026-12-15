defmodule Wardmast.Test.StorageSpike.PostgresWidget do
  @moduledoc """
  The storage-shim spike fixture (bd-ikxop3) on `AshPostgres.DataLayer`, in
  every build: `Wardmast.Resource.Storage.section/3` is the expansion
  `storage/2` uses, so compiling this proves the `postgres` half of the shim,
  `references` and `custom_indexes` included. Its twin on the other data layer
  declares the same block, and `Wardmast.Resource.StorageTest` compares the
  two. Its repo is its own `PostgresRepo`; it is in no domain and never queried.
  """
  use Ash.Resource, domain: nil, data_layer: AshPostgres.DataLayer

  alias Wardmast.Test.StorageSpike.PostgresRepo
  require Wardmast.Resource.Storage

  Wardmast.Resource.Storage.section :postgres, "storage_spike_widgets", repo: PostgresRepo do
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
