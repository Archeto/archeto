defmodule Wardmast.DbFlavour do
  @moduledoc """
  The one gate for operations that only make sense on the SQLite flavour
  (PG-7, bd-c9uk4e): `PRAGMA optimize`, SQLCipher, the `VACUUM INTO` backup.

  The flavour is a compile-time constant of the build
  (`Wardmast.Repo.adapter_flavour/0`); every gated operation takes a `:flavour`
  option defaulting to it so the Postgres branch is testable from a SQLite build.
  """

  @type flavour :: :sqlite | :postgres

  @doc "The build's flavour."
  @spec current() :: flavour()
  def current, do: Wardmast.Repo.adapter_flavour()

  @spec sqlite?(flavour()) :: boolean()
  def sqlite?(flavour \\ current()), do: flavour == :sqlite

  @doc """
  `:ok` on SQLite; on Postgres `{:error, {:postgres_flavour, message}}` saying
  `operation` is SQLite-only and pointing at the operator's Postgres tooling.
  """
  @spec require_sqlite(String.t(), flavour()) :: :ok | {:error, {:postgres_flavour, String.t()}}
  def require_sqlite(operation, flavour \\ current()) do
    if sqlite?(flavour) do
      :ok
    else
      {:error,
       {:postgres_flavour,
        "#{operation} is SQLite-only and this is the Postgres flavour. " <>
          "Use your Postgres tooling (pg_dump / pg_restore, managed-database backups, " <>
          "at-rest encryption on the database server or volume)."}}
    end
  end

  @doc """
  `:ok` on Postgres; on SQLite `{:error, {:sqlite_flavour, message}}` saying
  `operation` needs the Postgres build (the SQLite -> Postgres import writes
  through the Postgres flavour's migrated schema, bd-88j3e1).
  """
  @spec require_postgres(String.t(), flavour()) :: :ok | {:error, {:sqlite_flavour, String.t()}}
  def require_postgres(operation, flavour \\ current()) do
    if sqlite?(flavour) do
      {:error,
       {:sqlite_flavour,
        "#{operation} is Postgres-only and this is the SQLite flavour. " <>
          "Run it from the Postgres release (the server image's `bin/wardmast`)."}}
    else
      :ok
    end
  end
end
