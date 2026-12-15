defmodule Wardmast.Repo.Flavour do
  @moduledoc """
  `use Wardmast.Repo.Flavour, opts` is `use AshSqlite.Repo, opts` in the
  default build and `use AshPostgres.Repo, opts` in a
  `WARDMAST_DB_ADAPTER=postgres` build (`Wardmast.Resource.Storage.repo_base/1`
  of the flavour), plus `adapter_flavour/0`. Only the chosen repo's `use` is
  expanded, so the other's code never exists in the build. `Wardmast.Repo` is
  its one user.
  """

  alias Wardmast.Resource.Storage

  defmacro __using__(opts) do
    flavour = Storage.flavour()

    quote do
      use unquote(Storage.repo_base(flavour)), unquote(opts)

      @doc """
      The storage flavour this build was compiled for, `:sqlite` or `:postgres`
      (`Wardmast.Resource.Storage`). Fixed at compile time: the runtime
      environment cannot change it.
      """
      @spec adapter_flavour() :: Storage.flavour()
      def adapter_flavour, do: unquote(flavour)
    end
  end
end
