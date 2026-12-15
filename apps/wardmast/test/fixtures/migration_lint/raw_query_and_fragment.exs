defmodule Wardmast.Repo.Migrations.LintFixtureRawQuery do
  use Ecto.Migration

  def up do
    create table(:lint_widgets) do
      add :at, :utc_datetime, default: fragment("(datetime('now'))")
    end

    repo().query!("UPDATE lint_widgets SET at = at")
    Ecto.Adapters.SQL.query!(repo(), "SELECT 1", [])
  end

  def down, do: drop(table(:lint_widgets))
end
