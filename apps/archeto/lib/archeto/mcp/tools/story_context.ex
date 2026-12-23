defmodule Archeto.MCP.Tools.StoryContext do
  @moduledoc """
  `Archeto.MCP.Tools` handler for `story_context_updated` (bd-2jtoqw,
  `docs/design/story-planning-support.md` §5.5): mark an epic's landed
  children as reflected in its story folder. Coordinator only.
  """

  alias Archeto.MCP.Scope
  alias Archeto.MCP.Tools
  alias Archeto.Tasks.StoryContextUpdates

  @doc """
  Mark the open story updates of `epic_id` handled: the `children` named, or
  `all: true`. Returns `handled` and `open`.
  """
  @spec story_context_updated(Scope.t(), map()) :: {:ok, map()} | {:error, {atom(), String.t()}}
  def story_context_updated(%Scope{} = scope, args) do
    with {:ok, epic_id} <- Tools.require_string(args, "epic_id"),
         {:ok, epic} <- Tools.fetch_task(scope, args, epic_id),
         {:ok, selection} <- StoryContextUpdates.selection(args) do
      opts = [by: Archeto.PaperTrail.actor_label(scope), note: Tools.fetch_string(args, "note")]

      case StoryContextUpdates.mark_handled(epic.id, selection, opts) do
        {:ok, result} -> {:ok, result}
        {:error, reason} -> {:error, {:invalid, StoryContextUpdates.describe_error(reason)}}
      end
    end
  end
end
