defmodule Wardmast.Test.StorageSpike.SqliteRepo do
  @moduledoc """
  The repo of `Wardmast.Test.StorageSpike.SqliteWidget`: an `AshSqlite.Repo`
  in every build, which `Wardmast.Repo` is not in a Postgres one (AshSqlite
  asks the repo about transactions while the resource compiles). Never started.
  """
  use AshSqlite.Repo, otp_app: :wardmast

  @impl true
  def min_sqlite_version, do: %Version{major: 3, minor: 55, patch: 0}
end
