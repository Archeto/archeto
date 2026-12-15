defmodule Wardmast.Migrations.Paths do
  @moduledoc """
  Where `Wardmast.Repo`'s migrations live, per storage flavour
  (`Wardmast.Resource.Storage`; bd-6qgvtd, `docs/database-migrations.md`).

  Three directories under `priv/repo/`:

    * `migrations/` — the legacy SQLite history, **frozen** at
      `baseline_version/0`. Nothing is added to it.
    * `migrations_postgres/` — one baseline migration at `baseline_version/0`,
      generated from the resources, plus the hand-written PL/pgSQL versions of
      what SQLite spells as triggers.
    * `migrations_common/` — every migration after `baseline_version/0`, in
      portable Ecto DSL only (`Wardmast.Migrations.Lint` enforces it).

  A SQLite database runs `[legacy, common]`, a Postgres one
  `[postgres baseline, common]`. Because the baseline's version is the legacy
  head, both end on the same schema and share `schema_migrations` versions from
  there on.
  """

  @baseline_version 20_261_211_200_000

  @legacy "priv/repo/migrations"
  @postgres "priv/repo/migrations_postgres"
  @common "priv/repo/migrations_common"

  @type flavour :: :sqlite | :postgres

  @doc "The version of the newest legacy migration, and of the Postgres baseline."
  @spec baseline_version() :: pos_integer()
  def baseline_version, do: @baseline_version

  @doc "The frozen SQLite history."
  @spec legacy() :: Path.t()
  def legacy, do: app_path(@legacy)

  @doc "The Postgres baseline directory."
  @spec postgres_baseline() :: Path.t()
  def postgres_baseline, do: app_path(@postgres)

  @doc "Portable migrations after the baseline."
  @spec common() :: Path.t()
  def common, do: app_path(@common)

  @doc "The absolute migration directories `flavour` runs, in order."
  @spec for_flavour(flavour()) :: [Path.t()]
  def for_flavour(:sqlite), do: [legacy(), common()]
  def for_flavour(:postgres), do: [postgres_baseline(), common()]

  @doc "The directories for the flavour this build was compiled for."
  @spec current() :: [Path.t()]
  def current, do: for_flavour(Wardmast.Repo.adapter_flavour())

  @doc """
  The same directories relative to the app, for `mix ecto.migrate
  --migrations-path` (`apps/wardmast/mix.exs` builds its aliases from this
  list for the flavour named by `WARDMAST_DB_ADAPTER`).
  """
  @spec relative(flavour()) :: [Path.t()]
  def relative(:sqlite), do: [@legacy, @common]
  def relative(:postgres), do: [@postgres, @common]

  # `Application.app_dir/2` is the source tree under mix and the packaged
  # `lib/wardmast-<vsn>/priv` in a release.
  defp app_path(rel), do: Application.app_dir(:wardmast, rel)
end
