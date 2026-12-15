defmodule Wardmast.DbAdapterConfig do
  @moduledoc false

  # bd-ikxop3: `config :wardmast, :db_adapter` is the storage build flavour that
  # Wardmast.Resource.Storage reads at compile time. config/config.exs sets it
  # from WARDMAST_DB_ADAPTER through here, so a typo fails the build instead of
  # quietly compiling the SQLite flavour.
  #
  # The spellings are exact on purpose: every mix.exs builds into
  # `_build_postgres` instead of `_build` when WARDMAST_DB_ADAPTER is exactly
  # "postgres", so that a Postgres build never overwrites the SQLite one, and
  # it must agree with this on which flavour a value means.
  def flavour!(value) do
    case value do
      nil ->
        :sqlite

      "" ->
        :sqlite

      "sqlite" ->
        :sqlite

      "postgres" ->
        :postgres

      other ->
        raise ArgumentError,
              "WARDMAST_DB_ADAPTER must be \"sqlite\" (the default) or \"postgres\", " <>
                "got: #{inspect(other)}"
    end
  end
end
