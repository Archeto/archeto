defmodule Archeto.Tasks.Issue.Changes.CancelDeferredPasses do
  @moduledoc """
  After-action hook for `:close` and `:await_verification` (bd-4l7l2n): cancel
  any fix, conflict or resume round the board scheduler is holding for this
  ticket until a slot frees. The ticket is done (its PR merged, or it was
  closed), so replaying the round would spawn a worker on a finished ticket
  and hold a scarce slot.

  Best-effort: no scheduler running is not a failure. Once the transition
  commits (`Archeto.Repo.after_commit/1`, PG-5): one that rolls back keeps its
  rounds.
  """

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _cs, issue ->
      module = Application.get_env(:archeto, :resume_deferrer, Archeto.Board.Autopilot)
      Archeto.Repo.after_commit(fn -> module.cancel_deferred(issue.id) end)
      {:ok, issue}
    end)
  end
end
