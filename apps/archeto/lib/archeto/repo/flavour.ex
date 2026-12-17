defmodule Archeto.Repo.Flavour do
  @moduledoc """
  `use Archeto.Repo.Flavour, opts` is `use AshSqlite.Repo, opts` in the
  default build and `use AshPostgres.Repo, opts` in a
  `WARDMAST_DB_ADAPTER=postgres` build (`Archeto.Resource.Storage.repo_base/1`
  of the flavour), plus `adapter_flavour/0`. Only the chosen repo's `use` is
  expanded, so the other's code never exists in the build. `Archeto.Repo` is
  its one user.
  """

  alias Archeto.Resource.Storage

  defmacro __using__(opts) do
    flavour = Storage.flavour()

    quote do
      use unquote(Storage.repo_base(flavour)), unquote(opts)

      @doc """
      The storage flavour this build was compiled for, `:sqlite` or `:postgres`
      (`Archeto.Resource.Storage`). Fixed at compile time: the runtime
      environment cannot change it.
      """
      @spec adapter_flavour() :: Storage.flavour()
      def adapter_flavour, do: unquote(flavour)
    end
  end
end
