defmodule Archeto.Repo.Migrations.AddStoryContextAndUpdates do
  @moduledoc """
  Epic story context (bd-2jtoqw, `docs/design/story-planning-support.md` §3.1
  and §5.2): `issues.story_context` names an epic's planning folder,
  `issues.story_context_due` is the reminder sentence the server writes, and
  `story_context_updates` holds one row per landing of a child.
  """

  use Ecto.Migration

  def change do
    alter table(:issues) do
      add :story_context, :map
      add :story_context_due, :text
    end

    create table(:story_context_updates, primary_key: false) do
      add :id, :uuid, null: false, primary_key: true
      add :epic_id, :text, null: false
      add :child_id, :text, null: false
      add :child_title, :text
      add :pr_ref, :text
      add :landed_at, :utc_datetime_usec, null: false
      add :handled_at, :utc_datetime_usec
      add :handled_by, :text
      add :note, :text
    end

    # One row per landing: the hook and the sweep may both record it.
    create unique_index(:story_context_updates, [:epic_id, :child_id, :landed_at],
             name: "story_context_updates_epic_child_landed_index"
           )

    create index(:story_context_updates, [:epic_id, :handled_at],
             name: "story_context_updates_epic_handled_index"
           )
  end
end
