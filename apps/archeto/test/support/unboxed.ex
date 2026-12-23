defmodule Archeto.Test.Unboxed do
  @moduledoc """
  Real concurrent writers for the Postgres flavour (PG-5, bd-5isz7d).

  The SQL sandbox gives a test one transaction that never commits: a second
  process either shares that connection (and so queues behind it) or cannot see
  its rows. Neither is a race. Work run through this module happens outside the
  sandbox, each process on a connection of its own whose writes really commit,
  which is how two server processes (or two server replicas) meet.

  Committed rows outlive the test, so a test that uses this module

    * is `async: false` — a sync module runs alone, so no other test reads its
      rows while they exist;
    * is tagged `:postgres_flavour` — `purge_workspace!/1` is Postgres SQL, and
      the SQLite flavour serialises writers anyway;
    * puts everything it writes in a workspace of its own and calls
      `purge_workspace!/1` for it when done.
  """

  alias Archeto.Repo
  alias Ecto.Adapters.SQL.Sandbox

  @doc "Runs `fun` on a connection of its own, outside the sandbox: what it writes commits."
  @spec run((-> result)) :: result when result: term()
  def run(fun) when is_function(fun, 0), do: Sandbox.unboxed_run(Repo, fun)

  @doc """
  Runs every function in `funs` at the same moment: each in its own process, on
  its own unboxed connection, held at a barrier until all of them have one.
  Returns the results in the order of `funs`.
  """
  @spec race([(-> term())], timeout()) :: [term()]
  def race(funs, timeout \\ 30_000) when is_list(funs) do
    parent = self()

    tasks =
      Enum.map(funs, fn fun ->
        Task.async(fn ->
          run(fn ->
            send(parent, {:racer_ready, self()})

            receive do
              :go -> fun.()
            end
          end)
        end)
      end)

    racers =
      for _task <- tasks do
        receive do
          {:racer_ready, pid} -> pid
        after
          timeout -> raise "a racer never got a connection"
        end
      end

    Enum.each(racers, &send(&1, :go))
    Task.await_many(tasks, timeout)
  end

  @doc """
  Deletes everything a test workspace wrote: its tickets' edges and paper trail,
  every row keyed by one of its tickets or by the workspace, the tickets, and the
  workspace — in foreign-key order. Idempotent.
  """
  @spec purge_workspace!(String.t()) :: :ok
  def purge_workspace!(workspace_id) when is_binary(workspace_id) do
    run(fn ->
      ws = Ecto.UUID.dump!(workspace_id)
      %{rows: rows} = Repo.query!("SELECT id FROM issues WHERE workspace_id = $1", [ws])
      ids = List.flatten(rows)

      %{rows: dep_rows} =
        Repo.query!(
          "SELECT id::text FROM dependencies WHERE from_issue_id = ANY($1) OR to_issue_id = ANY($1)",
          [ids]
        )

      dep_ids = List.flatten(dep_rows)

      delete_keyed!(["version_source_id"], dep_ids, ["dependencies"])
      Repo.query!("DELETE FROM dependencies WHERE id::text = ANY($1)", [dep_ids])

      delete_keyed!(
        ~w(issue_id task_id ticket_id version_source_id epic_id child_id),
        [workspace_id | ids],
        ~w(issues workspaces dependencies)
      )

      delete_keyed!(["workspace_id"], [workspace_id], ~w(issues workspaces))
      Repo.query!("DELETE FROM issues WHERE workspace_id = $1", [ws])
      Repo.query!("DELETE FROM workspaces WHERE id = $1", [ws])
      :ok
    end)
  end

  # Every public base table (other than `skip`) with one of `columns`: delete its
  # rows whose value is one of `values`. Compared as text, so uuid and string
  # keys both match.
  defp delete_keyed!(_columns, [], _skip), do: :ok

  defp delete_keyed!(columns, values, skip) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT c.table_name, c.column_name
        FROM information_schema.columns c
        JOIN information_schema.tables t
          ON t.table_schema = c.table_schema AND t.table_name = c.table_name
        WHERE c.table_schema = 'public' AND t.table_type = 'BASE TABLE'
          AND c.column_name = ANY($1) AND NOT (c.table_name = ANY($2))
        """,
        [columns, skip]
      )

    for [table, column] <- rows do
      Repo.query!(~s[DELETE FROM "#{table}" WHERE "#{column}"::text = ANY($1)], [values])
    end

    :ok
  end
end
