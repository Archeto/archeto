defmodule Wardmast.Repo.Migrations.LintFixturePortable do
  use Ecto.Migration

  def change do
    create table(:lint_widgets, primary_key: false) do
      add :id, :text, primary_key: true
      add :name, :text, null: false
    end

    create index(:lint_widgets, [:name], unique: true)
  end
end
