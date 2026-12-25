defmodule Archeto.Repo.Migrations.AddAcceptanceChecks do
  @moduledoc """
  Command-verified acceptance checks (bd-mag0uy,
  `docs/design/story-planning-support.md` §3.1): the ticket's own check items, the
  repo file that holds more of them, whether that file is append-only, and what
  each review round's run of them said.
  """

  use Ecto.Migration

  def change do
    alter table(:issues) do
      add :acceptance_checks, {:array, :map}
      add :acceptance_checks_path, :text
      add :acceptance_append_only, :boolean, null: false, default: false
    end

    alter table(:review_gate_rounds) do
      add :check_results, :map
    end
  end
end
