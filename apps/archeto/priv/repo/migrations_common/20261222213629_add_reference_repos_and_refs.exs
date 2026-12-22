defmodule Archeto.Repo.Migrations.AddReferenceReposAndRefs do
  @moduledoc """
  Read-only reference repos (bd-6hu632, `docs/design/story-planning-support.md`
  §3.1): `issues.reference_repos` names the `{repo, ref}` pairs a ticket reads,
  and `worker_runs.reference_refs` records the commits a run mounted.
  """

  use Ecto.Migration

  def change do
    alter table(:issues) do
      add :reference_repos, {:array, :map}, null: false, default: []
    end

    alter table(:worker_runs) do
      add :reference_refs, {:array, :map}
    end
  end
end
