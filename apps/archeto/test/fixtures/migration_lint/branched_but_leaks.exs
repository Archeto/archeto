defmodule Archeto.Repo.Migrations.LintFixtureLeaks do
  use Ecto.Migration

  def up do
    if Archeto.Repo.adapter_flavour() == :postgres do
      execute("SELECT 1")
    end

    # Outside the branch: raw SQL on both adapters.
    execute("SELECT 2")
  end

  def down, do: :ok
end
