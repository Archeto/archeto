defmodule Wardmast.Test.StorageSpike.PostgresRepo do
  @moduledoc """
  The repo of `Wardmast.Test.StorageSpike.PostgresWidget`: an
  `AshPostgres.Repo` in every build, which `Wardmast.Repo` is not in a SQLite
  one. Never started.
  """
  use AshPostgres.Repo, otp_app: :wardmast

  @impl true
  def installed_extensions, do: ["ash-functions"]

  @impl true
  def min_pg_version, do: %Version{major: 16, minor: 0, patch: 0}
end
