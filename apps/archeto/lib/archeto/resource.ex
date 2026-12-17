defmodule Archeto.Resource do
  @moduledoc """
  The base of every Ash resource kept in `Archeto.Repo`: `use Ash.Resource` on
  this build's data layer (`Archeto.Resource.Storage.data_layer/0`), with
  `Archeto.Resource.Storage.storage/2` imported for the resource's table.

      use Archeto.Resource,
        otp_app: :archeto,
        domain: Archeto.Tasks,
        extensions: [AshPaperTrail.Resource]

      storage "issues" do
        custom_indexes do
          index [:state]
        end
      end

  The options are `use Ash.Resource`'s without `:data_layer`, which the build
  flavour (`WARDMAST_DB_ADAPTER`) picks; passing one raises. A resource on
  another data layer (ETS, embedded) uses `Ash.Resource` directly.
  """

  alias Archeto.Resource.Storage

  defmacro __using__(opts) do
    if Keyword.has_key?(opts, :data_layer) do
      raise ArgumentError,
            "use Archeto.Resource takes no :data_layer: the build flavour picks it " <>
              "(#{inspect(Storage.data_layer())} in this build, see Archeto.Resource.Storage). " <>
              "A resource on another data layer uses Ash.Resource directly."
    end

    # `use Ash.Resource` ignores options that are not quoted literals, so the
    # data layer goes in as the module itself. Ahead of `extensions:`, where every
    # resource had it, so the resource's extensions keep their order.
    opts = [{:data_layer, Storage.data_layer()} | opts]

    quote do
      use Ash.Resource, unquote(opts)
      import Archeto.Resource.Storage, only: [storage: 1, storage: 2]
    end
  end
end
