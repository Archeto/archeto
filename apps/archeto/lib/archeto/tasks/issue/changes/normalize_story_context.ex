defmodule Archeto.Tasks.Issue.Changes.NormalizeStoryContext do
  @moduledoc """
  `story_context` (bd-2jtoqw) is for epics only and validated by
  `Archeto.Tasks.StoryContext.normalize/2`. The server writes `bound_at` when
  the field goes from unset to set and keeps it when the folder changes.
  Removing the field, or retyping the epic away, clears the field and its
  reminder sentence.
  """

  use Ash.Resource.Change

  alias Archeto.Tasks.StoryContext
  alias Ash.Changeset

  @impl true
  def change(changeset, _opts, _context) do
    Changeset.before_action(changeset, fn changeset ->
      cond do
        Changeset.changing_attribute?(changeset, :story_context) -> apply_value(changeset)
        retyped_away?(changeset) and changeset.data.story_context != nil -> clear(changeset)
        true -> changeset
      end
    end)
  end

  defp retyped_away?(changeset) do
    Changeset.changing_attribute?(changeset, :issue_type) and
      Changeset.get_attribute(changeset, :issue_type) != :epic
  end

  defp apply_value(changeset) do
    value = Changeset.get_attribute(changeset, :story_context)
    workspace_id = Changeset.get_attribute(changeset, :workspace_id)

    if value not in [nil, %{}] and Changeset.get_attribute(changeset, :issue_type) != :epic do
      add_error(changeset, "only an epic may carry a story_context")
    else
      case StoryContext.normalize(value, workspace_id) do
        {:ok, nil} -> clear(changeset)
        {:ok, context} -> bind(changeset, context)
        {:error, message} -> add_error(changeset, message)
      end
    end
  end

  defp bind(changeset, context) do
    bound_at =
      case changeset.data do
        %{story_context: %{"bound_at" => bound_at}} -> bound_at
        _ -> DateTime.utc_now() |> DateTime.to_iso8601()
      end

    Changeset.force_change_attribute(
      changeset,
      :story_context,
      Map.put(context, "bound_at", bound_at)
    )
  end

  defp clear(changeset) do
    changeset
    |> Changeset.force_change_attribute(:story_context, nil)
    |> Changeset.force_change_attribute(:story_context_due, nil)
  end

  defp add_error(changeset, message),
    do: Changeset.add_error(changeset, field: :story_context, message: message)
end
