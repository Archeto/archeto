defmodule Archeto.Tasks.Issue.Changes.NormalizeReferenceRepos do
  @moduledoc """
  Validate and normalise `reference_repos` (bd-6hu632) on create and on an update
  that changes it: string keys, exact duplicates dropped, each `ref` a plain git
  ref and each `repo` a `repo_paths` key of the ticket's workspace (canonicalised
  onto the configured spelling).
  """

  use Ash.Resource.Change

  alias Archeto.Tasks.ReferenceRepos
  alias Ash.Changeset

  @impl true
  def change(changeset, _opts, _context) do
    Changeset.before_action(changeset, fn changeset ->
      if Changeset.changing_attribute?(changeset, :reference_repos),
        do: normalize(changeset),
        else: changeset
    end)
  end

  defp normalize(changeset) do
    workspace_id = Changeset.get_attribute(changeset, :workspace_id)
    entries = Changeset.get_attribute(changeset, :reference_repos)

    case ReferenceRepos.normalize(entries, workspace_id) do
      {:ok, normalized} ->
        Changeset.force_change_attribute(changeset, :reference_repos, normalized)

      {:error, message} ->
        Changeset.add_error(changeset, field: :reference_repos, message: message)
    end
  end
end
