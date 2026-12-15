defmodule Wardmast.DbAdapterConfigTest do
  use ExUnit.Case, async: true

  # config/config.exs requires config/support/db_adapter_config.ex before this
  # suite starts, so Wardmast.DbAdapterConfig is already loaded.
  alias Wardmast.DbAdapterConfig

  test "an unset or empty WARDMAST_DB_ADAPTER is the SQLite flavour" do
    assert DbAdapterConfig.flavour!(nil) == :sqlite
    assert DbAdapterConfig.flavour!("") == :sqlite
  end

  test "sqlite and postgres name their flavours" do
    assert DbAdapterConfig.flavour!("sqlite") == :sqlite
    assert DbAdapterConfig.flavour!("postgres") == :postgres
  end

  # Every mix.exs picks `_build_postgres` on the exact string "postgres", so a
  # near miss must fail the build rather than compile the SQLite flavour.
  test "anything else fails, naming the variable" do
    for value <- ["postgresql", "Postgres", "pg", " postgres", "mysql"] do
      assert_raise ArgumentError, ~r/WARDMAST_DB_ADAPTER/, fn ->
        DbAdapterConfig.flavour!(value)
      end
    end
  end

  test "config sets :db_adapter from the WARDMAST_DB_ADAPTER this build ran with" do
    assert Application.fetch_env!(:wardmast, :db_adapter) ==
             DbAdapterConfig.flavour!(System.get_env("WARDMAST_DB_ADAPTER"))
  end
end
