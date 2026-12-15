defmodule Wardmast.Repo.Migrations.LintFixtureBranched do
  use Ecto.Migration

  def up do
    case Wardmast.Repo.adapter_flavour() do
      :postgres ->
        execute("CREATE FUNCTION lint_fixture() RETURNS int AS 'SELECT 1' LANGUAGE sql")

      :sqlite ->
        execute("CREATE VIEW lint_fixture AS SELECT 1")
    end

    if Wardmast.Repo.adapter_flavour() == :postgres do
      execute("SELECT 1")
    end

    cond do
      repo().__adapter__() == Ecto.Adapters.Postgres -> execute("SELECT 2")
      true -> :ok
    end
  end

  def down, do: :ok
end
