defmodule Wardmast.Release.DbImport.Smoke do
  @moduledoc """
  The "boot smoke" of the SQLite -> Postgres import (PG-8, bd-88j3e1): what the
  server does in its first seconds against the imported database, without
  starting the server.

  It starts `Wardmast.Repo` as an unnamed dynamic repo on the target, checks that
  no migration is pending, and reads a row of every Ash resource through the
  resource's own types. A column the import stored in a form Ash cannot load
  (a uuid, a `jsonb`, an array, a timestamp) fails here, not on the first request
  after the cutover. Nothing is written.
  """

  alias Wardmast.Release.DbImport.Scratch

  @doc "`:ok`, or `{:error, detail}` naming the first migration/resource that failed."
  @spec run(keyword()) :: :ok | {:error, term()}
  def run(target_opts) do
    ensure_apps()

    opts =
      target_opts
      |> Keyword.take([:hostname, :port, :username, :password, :database, :ssl])
      |> Keyword.merge(Scratch.repo_overrides())

    case Wardmast.Repo.start_link(opts) do
      {:ok, pid} ->
        previous = Wardmast.Repo.put_dynamic_repo(pid)

        try do
          with :ok <- pending_check(pid), do: read_resources()
        after
          Wardmast.Repo.put_dynamic_repo(previous)
          Supervisor.stop(pid)
        end

      {:error, reason} ->
        {:error, %{stage: :connect, reason: inspect(reason)}}
    end
  end

  defp ensure_apps do
    Application.load(:wardmast)
    Enum.each([:ash, :ash_postgres, :postgrex, :ecto_sql], &Application.ensure_all_started/1)
  end

  defp pending_check(pid) do
    pending =
      Wardmast.Repo
      |> Ecto.Migrator.migrations(Wardmast.Migrations.Paths.current(), dynamic_repo: pid)
      |> Enum.filter(fn {status, _version, _name} -> status == :down end)

    if pending == [], do: :ok, else: {:error, %{stage: :migrations, pending: length(pending)}}
  end

  defp read_resources do
    failures =
      :wardmast
      |> Application.fetch_env!(:ash_domains)
      |> Enum.flat_map(&Ash.Domain.Info.resources/1)
      |> Enum.uniq()
      |> Enum.filter(&(Ash.DataLayer.data_layer(&1) == AshPostgres.DataLayer))
      |> Enum.flat_map(&read_one/1)

    if failures == [], do: :ok, else: {:error, %{stage: :resources, failed: failures}}
  end

  defp read_one(resource) do
    case Ash.Resource.Info.primary_action(resource, :read) do
      nil ->
        []

      _action ->
        case resource |> Ash.Query.limit(1) |> Ash.read(authorize?: false) do
          {:ok, _} -> []
          {:error, error} -> [%{resource: inspect(resource), error: Exception.message(error)}]
        end
    end
  rescue
    error -> [%{resource: inspect(resource), error: Exception.message(error)}]
  end
end
