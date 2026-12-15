defmodule Wardmast.RepoFlavourTest do
  @moduledoc """
  `Wardmast.Repo` is built on the storage flavour's Ash repo, and
  `Wardmast.Repo.adapter_flavour/0` reports the flavour at runtime (bd-ikxop3).
  Written against whichever flavour this build is, so it holds in both.
  """
  # Swaps `:wardmast, :db_adapter` in the application environment.
  use ExUnit.Case, async: false

  alias Wardmast.Resource.Storage

  @other %{sqlite: :postgres, postgres: :sqlite}

  # What only one flavour's repo defines (the `if` in Wardmast.Repo).
  @own_callbacks %{sqlite: [min_sqlite_version: 0], postgres: [min_pg_version: 0]}
  @extensions %{sqlite: [], postgres: ["ash-functions"]}

  defp other(flavour), do: Map.fetch!(@other, flavour)

  test "adapter_flavour/0 is the flavour compiled in; the runtime app env cannot move it" do
    flavour = Wardmast.Repo.adapter_flavour()

    assert flavour in [:sqlite, :postgres]
    assert flavour == Storage.flavour()
    assert Application.fetch_env!(:wardmast, :db_adapter) == flavour

    Application.put_env(:wardmast, :db_adapter, other(flavour))
    on_exit(fn -> Application.put_env(:wardmast, :db_adapter, flavour) end)

    assert Wardmast.Repo.adapter_flavour() == flavour
    assert Storage.flavour() == flavour
    assert Storage.data_layer() == Storage.data_layer(flavour)
  end

  test "maps each flavour to its Ash repo" do
    assert Storage.repo_base(:sqlite) == AshSqlite.Repo
    assert Storage.repo_base(:postgres) == AshPostgres.Repo
  end

  test "is built on this flavour's Ash repo, not the other's" do
    flavour = Storage.flavour()

    behaviours =
      :attributes
      |> Wardmast.Repo.module_info()
      |> Keyword.get_values(:behaviour)
      |> List.flatten()

    assert Storage.repo_base(flavour) in behaviours
    refute Storage.repo_base(other(flavour)) in behaviours
  end

  test "defines this flavour's own callbacks and extensions, none of the other's" do
    Code.ensure_loaded!(Wardmast.Repo)
    flavour = Storage.flavour()

    for {fun, arity} <- Map.fetch!(@own_callbacks, flavour) do
      assert function_exported?(Wardmast.Repo, fun, arity), "missing #{fun}/#{arity}"
    end

    for {fun, arity} <- Map.fetch!(@own_callbacks, other(flavour)) do
      refute function_exported?(Wardmast.Repo, fun, arity), "unexpected #{fun}/#{arity}"
    end

    assert Wardmast.Repo.installed_extensions() == Map.fetch!(@extensions, flavour)
  end
end
