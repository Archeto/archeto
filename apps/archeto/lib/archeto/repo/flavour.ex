defmodule Archeto.Repo.Flavour do
  @moduledoc """
  `use Archeto.Repo.Flavour, opts` is `use AshSqlite.Repo, opts` in the
  default build and `use AshPostgres.Repo, opts` in a
  `WARDMAST_DB_ADAPTER=postgres` build (`Archeto.Resource.Storage.repo_base/1`
  of the flavour), plus `adapter_flavour/0` and `after_commit/1`. Only the
  chosen repo's `use` is expanded, so the other's code never exists in the
  build. `Archeto.Repo` is its one user.

  Both flavours get the same `transact/2` override: Ecto's, plus the
  `Archeto.Repo.AfterCommit` bookkeeping that runs `after_commit/1` callbacks
  when the outermost transaction commits. `transaction/2` (and through it every
  AshPostgres action transaction) calls `transact/2`, so it covers them all.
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

      @doc """
      Runs `fun` once the calling process's outermost transaction commits, or
      at once outside a transaction; never after a rollback
      (`Archeto.Repo.AfterCommit`, PG-5). For work that must not be seen
      before the write it reports on: PubSub broadcasts, post-commit
      side effects.
      """
      @spec after_commit((-> any())) :: :ok
      def after_commit(fun) when is_function(fun, 0),
        do: Archeto.Repo.AfterCommit.run(__MODULE__, fun)

      defoverridable transact: 1, transact: 2

      @doc """
      `c:Ecto.Repo.transact/2`, plus `after_commit/1`'s bookkeeping: the
      outermost level runs the callbacks registered inside it once it has
      committed, and drops them when it rolls back or raises.
      """
      def transact(fun_or_multi, opts \\ []) do
        level = Archeto.Repo.AfterCommit.enter(in_transaction?())

        try do
          result = super(fun_or_multi, opts)
          :ok = Archeto.Repo.AfterCommit.leave(level, result)
          result
        catch
          kind, reason ->
            :ok = Archeto.Repo.AfterCommit.abort(level)
            :erlang.raise(kind, reason, __STACKTRACE__)
        end
      end
    end
  end
end
