defmodule Archeto.MCP.EpicPairPolicy do
  @moduledoc """
  The tool-level allow/deny table for the `:epic_pair` scope tier (bd-3u5jb2,
  `docs/design/story-planning-support.md` §6.2).

  A tool is allowed only by being named here. It is denied when
  `Archeto.MCP.RefinePolicy` denies it (a refine session has no narrower reason
  to refuse anything), plus the reasons this table names itself. A tool a
  refine session may call and this table does not name is `:undecided`, which
  is denied and fails the build (`Archeto.MCP.EpicPairScopeTest`): widening
  the refine tier never widens this one by omission.

  As with `RefinePolicy`, being callable is not being unrestricted. Writes are
  gated to the epic's `parent_of` subtree (`Archeto.MCP.Tools.authorize_subtree/2`),
  and `ticket_promote` additionally needs the operator's confirmation of that one
  promotion (`Archeto.Sessions.PromotionGrants`).
  """

  alias Archeto.MCP.RefinePolicy

  @allow ~w(
    ticket_show ticket_list ticket_ready workspace_show workspace_config_get
    workspace_config_overview workspace_config_schema repo_list repo_show
    skill_list skill_get dep_list ticket_attachment_list ticket_attachment_get
    ticket_update ticket_update_progress ticket_create ticket_promote
    dep_add dep_remove pair_done
  )

  # Reasons that differ from the refine tier's.
  @deny %{
    "pair_open" => "an epic pair session never opens another session",
    "pair_end" =>
      "ending a session without Done is the operator's and the coordinator's to do"
  }

  @type decision :: :allow | {:deny, String.t()} | :undecided

  @doc "The decision for a tool name."
  @spec decision(String.t()) :: decision()
  def decision(name) when is_binary(name) do
    cond do
      name in @allow -> :allow
      reason = @deny[name] -> {:deny, reason}
      true -> inherited(RefinePolicy.decision(name))
    end
  end

  defp inherited({:deny, reason}),
    do: {:deny, String.replace(reason, "a refine session", "an epic pair session")}

  defp inherited(_), do: :undecided

  @doc "Whether an epic pair scope may call `name` at all (tool-level gate only)."
  @spec allow?(String.t()) :: boolean()
  def allow?(name) when is_binary(name), do: decision(name) == :allow

  @doc "Every tool name this table or the refine table decides."
  @spec decided() :: [String.t()]
  def decided, do: Enum.uniq(@allow ++ Map.keys(@deny) ++ RefinePolicy.decided())

  @doc "The tool names an epic pair scope may call."
  @spec allowed() :: [String.t()]
  def allowed, do: @allow

  @doc "The authorization message for a tool an epic pair session may not call."
  @spec denial_message(String.t()) :: String.t()
  def denial_message(name) when is_binary(name) do
    case decision(name) do
      {:deny, reason} -> "Tool #{name} is not permitted for an epic pair scope: #{reason}"
      _ -> "Tool #{name} is not permitted for an epic pair scope"
    end
  end
end
