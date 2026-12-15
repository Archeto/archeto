defmodule Wardmast.Repo.Migrations.LintFixtureRawExecute do
  use Ecto.Migration

  def up do
    execute("CREATE TRIGGER lint_fixture AFTER INSERT ON lint_widgets BEGIN SELECT 1; END")
  end

  def down, do: execute("DROP TRIGGER lint_fixture")
end
