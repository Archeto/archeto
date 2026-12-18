defmodule Archeto.Tasks.Issue.Changes.DropDispatchHold do
  @moduledoc """
  After-action hook for the `:close` action: drop any `DispatchQueue`-held
  dispatch intent for this task (bd-atjyzu), so a task that closes while its
  dispatch is held for quota doesn't sit there until the next drain
  re-discovers (and would otherwise re-queue) it.

  Best-effort: the queue may not be running for this workspace at all — the
  common case, since most tasks never hold — and that is not a failure.

  Once the close commits (`Archeto.Repo.after_commit/1`, PG-5): a close that
  rolls back keeps its hold.
  """

  use Ash.Resource.Change

  alias Archeto.Workflows.DispatchQueue

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _cs, issue ->
      Archeto.Repo.after_commit(fn -> DispatchQueue.drop(issue.workspace_id, issue.id) end)
      {:ok, issue}
    end)
  end
end
