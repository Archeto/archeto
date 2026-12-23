defmodule Archeto.Tasks.StoryContextUpdate do
  @moduledoc """
  One landing of a child under an epic with a story context (bd-2jtoqw,
  `docs/design/story-planning-support.md` §5.2). Open while `handled_at` is nil.

  `Archeto.Tasks.StoryContextUpdates` is the only writer. `epic_id` and
  `child_id` are plain strings, not foreign keys: a removed ticket's history
  stays.
  """

  use Archeto.Resource,
    otp_app: :archeto,
    domain: Archeto.Tasks

  storage "story_context_updates" do
    custom_indexes do
      index [:epic_id, :child_id, :landed_at],
        unique: true,
        name: "story_context_updates_epic_child_landed_index"

      index [:epic_id, :handled_at], name: "story_context_updates_epic_handled_index"
    end
  end

  actions do
    defaults [:read]

    create :record do
      primary? true
      accept [:epic_id, :child_id, :child_title, :pr_ref, :landed_at]
    end

    update :handle do
      require_atomic? false
      accept [:handled_at, :handled_by, :note]
    end
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :epic_id, :string, allow_nil?: false, public?: true
    attribute :child_id, :string, allow_nil?: false, public?: true
    attribute :child_title, :string, public?: true
    attribute :pr_ref, :string, public?: true
    attribute :landed_at, :utc_datetime_usec, allow_nil?: false, public?: true
    attribute :handled_at, :utc_datetime_usec, public?: true
    attribute :handled_by, :string, public?: true
    attribute :note, :string, public?: true
  end
end
