defmodule Archeto.Tasks.Issue.Changes.NormalizeAcceptanceChecks do
  @moduledoc """
  `acceptance_checks` and `acceptance_checks_path` (bd-mag0uy), validated by
  `Archeto.Tasks.AcceptanceItems`.

  A value that would be ignored is refused
  (`Archeto.Tasks.Errors.AcceptanceCheckRefused`): a command or a checks file in
  a workspace that does not require review, and `human: true` until the merge
  hold exists. Clearing is always allowed, and so is every other write on a
  ticket whose workspace turned review off afterwards.
  """

  use Ash.Resource.Change

  alias Archeto.Tasks.AcceptanceItems
  alias Archeto.Tasks.Errors.AcceptanceCheckRefused
  alias Archeto.Tasks.Workspace
  alias Ash.Changeset

  @impl true
  def change(changeset, _opts, _context) do
    Changeset.before_action(changeset, fn changeset ->
      changeset
      |> normalize(:acceptance_checks, &AcceptanceItems.normalize/1, &check_items/2)
      |> normalize(:acceptance_checks_path, &AcceptanceItems.normalize_path/1, &check_path/2)
    end)
  end

  defp normalize(changeset, field, normalize, check) do
    if Changeset.changing_attribute?(changeset, field) do
      case normalize.(Changeset.get_attribute(changeset, field)) do
        {:ok, value} ->
          changeset |> Changeset.force_change_attribute(field, value) |> check.(value)

        {:error, message} ->
          Changeset.add_error(changeset, field: field, message: message)
      end
    else
      changeset
    end
  end

  defp check_items(changeset, items) do
    cond do
      Enum.any?(items || [], & &1["human"]) ->
        refuse(changeset, :acceptance_checks, :human_not_supported)

      AcceptanceItems.commands?(items) ->
        require_review(changeset, :acceptance_checks)

      true ->
        changeset
    end
  end

  defp check_path(changeset, nil), do: changeset
  defp check_path(changeset, _path), do: require_review(changeset, :acceptance_checks_path)

  defp require_review(changeset, field) do
    case Ash.get(Workspace, Changeset.get_attribute(changeset, :workspace_id)) do
      {:ok, workspace} ->
        if Workspace.review_required?(workspace),
          do: changeset,
          else: refuse(changeset, field, :review_not_required)

      # An unknown workspace is its own error, raised elsewhere.
      {:error, _} ->
        changeset
    end
  end

  defp refuse(changeset, field, reason) do
    Changeset.add_error(changeset, AcceptanceCheckRefused.exception(field: field, reason: reason))
  end
end
