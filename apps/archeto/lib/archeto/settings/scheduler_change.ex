defmodule Archeto.Settings.SchedulerChange do
  @moduledoc """
  One audit row per board scheduler pause or resume (bd-cl6zjn): `paused` is
  the state it moved to, `actor` who asked, `surface` where from (`dashboard`,
  `cli`, `api`, `mcp`), `at` when. Append-only; written by
  `Archeto.Board.Autopilot` through `Archeto.Settings.record_scheduler_change/3`.
  """

  use Archeto.Resource,
    otp_app: :archeto,
    domain: Archeto.Settings

  storage "scheduler_changes"

  actions do
    defaults [:read]

    create :create do
      primary? true
      accept [:paused, :actor, :surface]
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :paused, :boolean, allow_nil?: false, public?: true
    attribute :actor, :string, public?: true
    attribute :surface, :string, public?: true

    create_timestamp :at
  end
end
