defmodule Archeto.Repo.WriterLock do
  @moduledoc """
  Serialises a read-then-write section against every other writer of the same
  thing (PG-5, bd-5isz7d): a cycle check and the edge it admits, a rank
  renumber and the order it read, a recheck and the insert it guards.

  SQLite has one writer at a time, which is what those sections relied on; on
  Postgres two writers read the same snapshot and both act on it. A section
  names what it serialises as one or more **scopes** — a string, atom or tuple
  of them (`{"rank", workspace_id}`) — and runs inside `transaction/3`, or calls
  `lock!/1` from code that already runs in one (an Ash action's own hook).

  ## Postgres

  `lock!/1` takes a transaction-scoped advisory lock per scope
  (`pg_advisory_xact_lock`), released when the outermost transaction commits or
  rolls back. Under READ COMMITTED each statement after the lock sees what the
  previous holder committed, so a check made under it still holds at the
  write. Several scopes are taken in key order, so two sections that share
  some never deadlock on each other. Outside a transaction a lock would be
  released at the end of its own statement, so `lock!/1` does nothing there.

  A scope's key is the first 64 bits of its SHA-256, the same on every node.
  Keep scopes narrow (per workspace, per account): under the test sandbox a
  transaction-scoped lock lives until the test's own transaction ends.

  ## SQLite

  `lock!/1` is a no-op: the engine allows one writer. What a *deferred*
  transaction does not give is a read that stays valid — two connections that
  read and then write fail the second with `SQLITE_BUSY`. `transaction/3`
  therefore opens the transaction `IMMEDIATE`, taking the write lock before
  the first read (nested inside another transaction, the outer one's mode
  stands).

  ## Ash errors inside the transaction

  An Ash action that fails inside a caller's transaction answers differently per
  flavour. AshSqlite opens no transaction, so the action returns its error
  class (`{:error, %Ash.Error.Invalid{}}`) and the caller decides. AshPostgres
  runs the action inside the caller's transaction and, with
  `transaction_rollback_on_error?`, rolls that whole transaction back itself,
  with the action's changeset (or query, or action input) as the reason — the
  caller's own `{:error, _} -> Repo.rollback(_)` never runs. `transaction/3`
  turns such a reason into the error class the action would have returned, so a
  caller sees one shape on both flavours. Any other rollback reason is returned
  as it is.
  """

  alias Archeto.Repo
  alias Archeto.Repo.Dialect

  @typedoc """
  What a section serialises: a name (a string, atom or integer), or a tuple of
  names. `{"rank", id}` and `"rank:" <> id` are the same scope.
  """
  @type scope :: String.t() | atom() | integer() | tuple()

  @doc """
  `Archeto.Repo.transaction/2` holding the writer lock of every scope in
  `scopes` (`[]` for none: on SQLite still an `IMMEDIATE` transaction) before
  `fun` runs. Same result: `{:ok, value}`, or `{:error, reason}` after
  `Repo.rollback(reason)`, with an Ash action's rollback turned into its error
  class (see the moduledoc).
  """
  @spec transaction(scope() | [scope()], (-> result), keyword()) ::
          {:ok, result} | {:error, term()}
        when result: term()
  def transaction(scopes, fun, opts \\ []) when is_function(fun, 0) do
    Dialect.pick(%{
      sqlite: fn -> Repo.transaction(fun, Keyword.put_new(opts, :mode, :immediate)) end,
      postgres: fn ->
        Repo.transaction(
          fn ->
            lock!(scopes)
            fun.()
          end,
          opts
        )
      end
    }).()
    |> ash_error()
  end

  @ash_inputs [Ash.Changeset, Ash.Query, Ash.ActionInput]

  defp ash_error({:error, %struct{} = failed}) when struct in @ash_inputs,
    do: {:error, Ash.Error.to_error_class(failed)}

  defp ash_error(result), do: result

  @doc """
  Takes the writer lock of every scope in `scopes` for the rest of the current
  transaction (Postgres). A no-op on SQLite and outside a transaction.
  """
  @spec lock!(scope() | [scope()]) :: :ok
  def lock!(scopes) do
    Dialect.pick(%{sqlite: &one_writer/1, postgres: &advisory_xact_lock!/1}).(List.wrap(scopes))
  end

  defp one_writer(_scopes), do: :ok

  defp advisory_xact_lock!(scopes) do
    if Repo.in_transaction?() do
      scopes
      |> Enum.map(&key/1)
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.each(&Repo.query!("SELECT pg_advisory_xact_lock($1)", [&1]))
    end

    :ok
  end

  @doc "The advisory-lock key of `scope`: a signed 64-bit integer, stable across nodes."
  @spec key(scope()) :: integer()
  def key(scope) do
    <<key::signed-integer-64, _rest::binary>> = :crypto.hash(:sha256, "archeto:" <> name(scope))
    key
  end

  defp name(scope) when is_tuple(scope),
    do: scope |> Tuple.to_list() |> Enum.map_join(":", &name/1)

  defp name(scope) when is_atom(scope) or is_binary(scope) or is_integer(scope),
    do: to_string(scope)
end
