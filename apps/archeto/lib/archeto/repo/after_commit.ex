defmodule Archeto.Repo.AfterCommit do
  @moduledoc """
  Work that waits for the caller's transaction to commit (PG-5, bd-5isz7d).

  `Archeto.Repo.after_commit/1` runs a function once the calling process's
  outermost `Archeto.Repo` transaction has committed, or at once when the
  process is in no transaction. A rollback, or a raise out of the transaction,
  drops it. Callbacks run in the order they were registered, each at most once,
  and a callback that raises is logged without touching the transaction's
  result or the callbacks after it.

  ## Why

  SQLite runs an Ash action in no transaction (`AshSqlite` cannot transact), so
  a PubSub broadcast from an `after_action` hook followed a write that had
  already landed. AshPostgres runs every action that has hooks in a
  transaction, and `after_action` is inside it: a subscriber that reads the row
  from its own connection on hearing the news reads the row as it was, and a
  broadcast for a write that then rolls back announces something that never
  happened. The same was already true, on both flavours, of any broadcast made
  inside an explicit `Repo.transaction/2` (`Archeto.Tasks.Create`,
  `Archeto.Tasks.Rank`, the board's drag). Broadcasting through
  `after_commit/1` makes the announcement follow the commit wherever the write
  happens.

  ## How

  The bookkeeping is per process, as Ecto's transactions are. `Archeto.Repo`
  overrides `transact/2`, which `transaction/2` and every AshPostgres action
  transaction go through: the outermost level (`enter/1` with
  `in_transaction?` false) runs the queue when it returns `{:ok, _}` and drops
  it on anything else; nested levels leave it alone, because an inner commit
  is not a commit.
  """

  require Logger

  @queue {__MODULE__, :queue}

  @typedoc "Which level of the transaction nesting a `transact/2` call is."
  @type level :: :outermost | :nested

  @doc """
  Runs `fun` once the process's outermost transaction on `repo` commits; at
  once outside a transaction. Always `:ok`.
  """
  @spec run(module(), (-> any())) :: :ok
  def run(repo, fun) when is_function(fun, 0) do
    if in_transaction?(repo) do
      Process.put(@queue, [fun | Process.get(@queue, [])])
    else
      safely(fun)
    end

    :ok
  end

  @doc false
  # `Archeto.Repo.transact/2`, before the transaction starts. A queue left
  # over from a transaction this module never saw end (one opened around
  # `transact/2`) is older than this one: it runs now rather than leak.
  @spec enter(boolean()) :: level()
  def enter(true = _in_transaction?), do: :nested

  def enter(false) do
    run_all(take())
    :outermost
  end

  @doc false
  # `Archeto.Repo.transact/2`, with what the transaction returned.
  @spec leave(level(), term()) :: :ok
  def leave(:nested, _result), do: :ok
  def leave(:outermost, {:ok, _}), do: run_all(take())

  def leave(:outermost, _rolled_back) do
    _ = take()
    :ok
  end

  @doc false
  # `Archeto.Repo.transact/2`, when the transaction raised, threw or exited.
  @spec abort(level()) :: :ok
  def abort(:nested), do: :ok

  def abort(:outermost) do
    _ = take()
    :ok
  end

  defp take, do: @queue |> Process.delete() |> List.wrap() |> Enum.reverse()

  defp run_all(callbacks) do
    Enum.each(callbacks, &safely/1)
    :ok
  end

  defp safely(fun) do
    fun.()
  rescue
    e ->
      Logger.error(
        "Archeto.Repo.after_commit callback failed: " <>
          Exception.format(:error, e, __STACKTRACE__)
      )
  catch
    kind, reason ->
      Logger.error(
        "Archeto.Repo.after_commit callback failed: " <>
          Exception.format(kind, reason, __STACKTRACE__)
      )
  end

  # A repo that is not running (a script, a unit test without the database)
  # has no transaction to wait for.
  defp in_transaction?(repo) do
    repo.in_transaction?()
  rescue
    _ -> false
  end
end
