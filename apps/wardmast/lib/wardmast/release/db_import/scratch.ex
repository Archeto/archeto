defmodule Wardmast.Release.DbImport.Scratch do
  @moduledoc """
  The scratch database behind `--dry-run` (PG-8, bd-88j3e1).

  `with_database/2` creates a uniquely named database on the same server as the
  real target, migrates it to this release's head, hands its connection options
  to the caller and **always** drops it again, however the caller ends (a return,
  a raise, an exit). A dry run therefore exercises the whole import, the real
  migrations and the real verification, and leaves nothing behind.

  The role needs `CREATEDB`; without it the dry run says so and stops.
  """

  alias Wardmast.Release.DbImport.Target

  @doc """
  Create, migrate, run `fun` with the scratch database's connection options, drop.
  """
  @spec with_database(keyword(), (keyword() -> result)) :: result | {:error, term()}
        when result: term()
  def with_database(target_opts, fun) do
    name = "wardmast_import_dryrun_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

    with {:ok, admin} <- Target.connect(target_opts),
         :ok <- create(admin, name) do
      scratch_opts = Keyword.put(target_opts, :database, name)

      try do
        case migrate(scratch_opts) do
          :ok -> fun.(scratch_opts)
          {:error, _} = error -> error
        end
      after
        drop(admin, name)
        GenServer.stop(admin)
      end
    else
      {:error, reason} -> {:error, {:scratch_database, reason}}
    end
  end

  @doc "Names of any `wardmast_import_dryrun_*` databases on the server (what a leak would look like)."
  @spec leftovers(pid()) :: [String.t()]
  def leftovers(conn) do
    conn
    |> Target.query!(
      "SELECT datname FROM pg_database WHERE datname LIKE 'wardmast\\_import\\_dryrun\\_%'"
    )
    |> Enum.map(fn [name] -> name end)
  end

  defp create(admin, name) do
    case Postgrex.query(admin, "CREATE DATABASE #{Target.quote_ident(name)}", []) do
      {:ok, _} -> :ok
      {:error, error} -> {:error, {:create_database, Exception.message(error)}}
    end
  end

  defp drop(admin, name) do
    # FORCE (Postgres 13+) disconnects any pooled connection still open.
    Postgrex.query(admin, "DROP DATABASE IF EXISTS #{Target.quote_ident(name)} WITH (FORCE)", [])
  end

  # Migrate through `Wardmast.Repo` started as an unnamed dynamic repo, so the
  # app's own (sandboxed, in tests) repo is never touched.
  defp migrate(opts) do
    repo_opts =
      opts
      |> Keyword.take([:hostname, :port, :username, :password, :database, :ssl])
      |> Keyword.merge(repo_overrides())

    case Wardmast.Repo.start_link(repo_opts) do
      {:ok, pid} ->
        try do
          _ =
            Ecto.Migrator.run(Wardmast.Repo, Wardmast.Migrations.Paths.current(), :up,
              all: true,
              dynamic_repo: pid,
              log: false
            )

          :ok
        rescue
          error -> {:error, {:migrate, Exception.message(error)}}
        after
          Supervisor.stop(pid)
        end

      {:error, reason} ->
        {:error, {:migrate, reason}}
    end
  end

  @doc false
  @spec repo_overrides() :: keyword()
  def repo_overrides, do: [name: nil, pool: DBConnection.ConnectionPool, pool_size: 2, log: false]
end
