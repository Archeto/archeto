defmodule Archeto.Tasks.Issue.Changes.RankOnPromote do
  @moduledoc """
  Ranks a ticket last in its workspace when it moves Backlog → Ready, using
  the same `AssignRank.next_rank/1` a new ticket gets, so promotion order is
  dispatch order inside a priority band.

  Declared after `Changes.Transition`. It only acts when that change actually
  moved the ticket out of `:backlog`; the idempotent no-op of an already-Ready
  ticket leaves the rank alone. Like `AssignRank` it takes the workspace's rank
  lock before it reads the highest rank (PG-5).
  """

  use Ash.Resource.Change

  alias Archeto.Tasks.Issue.Changes.AssignRank
  alias Archeto.Tasks.Rank
  alias Ash.Changeset

  @impl true
  def change(changeset, _opts, _context) do
    if changeset.data.state == :backlog and Changeset.changing_attribute?(changeset, :state) do
      Changeset.before_action(changeset, fn cs ->
        :ok = Rank.lock_workspaces!(cs.data.workspace_id)
        Changeset.force_change_attribute(cs, :rank, AssignRank.next_rank(cs.data.workspace_id))
      end)
    else
      changeset
    end
  end
end
