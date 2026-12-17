defmodule Archeto.Extensions.Core do
  @moduledoc """
  Wardmast's own adapters, registered the way an external package would.

  `Archeto.Extensions` loads this first and applies exactly the same checks to
  it as to anything named in `config :archeto, :extensions`. Because it is
  first, its keys are the ones an external extension cannot shadow.
  """

  @behaviour Archeto.Extension

  alias Archeto.Agents.Routing
  alias Archeto.Extensions.Core.Values
  alias Archeto.Mergers

  @impl true
  def contributions do
    [
      {:agent, "claude", Archeto.Agents.Claude},
      {:agent, "gemini", Archeto.Agents.Gemini},
      {:agent, "codex", Archeto.Agents.Codex},
      {:agent, "grok", Archeto.Agents.Grok},
      {:tracker, "none", Archeto.Trackers.None},
      {:tracker, "jira", Archeto.Trackers.Jira},
      {:tracker, "shortcut", Archeto.Trackers.Shortcut},
      {:tracker, "linear", Archeto.Trackers.Linear},
      {:tracker, "github", Archeto.Trackers.GitHub},
      {:tracker, "gitlab", Archeto.Trackers.Gitlab},
      {:merger, "direct", Mergers.Direct},
      {:merger, "gitlab", Mergers.Gitlab},
      {:merger, "github", Mergers.Github},
      {:routing_policy, "static", Routing.Static},
      {:routing_policy, "by_priority", Routing.ByPriority},
      {:routing_policy, "by_difficulty", Routing.ByDifficulty},
      {:routing_policy, "by_budget", Routing.ByBudget},
      {:routing_policy, "round_robin", Routing.RoundRobin},
      {:quota_gate, "throttle", Archeto.Quota.Gate.Throttle},
      {:quota_gate, "continue", Archeto.Quota.Gate.Continue},
      {:session_provider, "claude_code", Archeto.Sessions.Provider.ClaudeCode},
      {:session_provider, "agy", Archeto.Sessions.Provider.Agy},
      {:mcp_agent_config, "claude", Archeto.MCP.AgentConfig.Claude},
      {:mcp_agent_config, "gemini", Archeto.MCP.AgentConfig.Gemini},
      {:mcp_agent_config, "codex", Archeto.MCP.AgentConfig.Codex},
      {:mcp_agent_config, "grok", Archeto.MCP.AgentConfig.Grok},
      {:mcp_agent_config, "qwen", Archeto.MCP.AgentConfig.Qwen},
      {:quota_snapshot, Atom.to_string(Archeto.Quota.AnthropicQuota),
       Archeto.Quota.Gate.Snapshot.Anthropic},
      {:quota_snapshot, Atom.to_string(Archeto.Quota.CodexQuota),
       Archeto.Quota.Gate.Snapshot.Codex},
      {:quota_snapshot, Atom.to_string(Archeto.Quota.GoogleQuota),
       Archeto.Quota.Gate.Snapshot.Google}
    ] ++ values()
  end

  defp values do
    types = ~w(task research bug feature epic chore decision)
    kinds = ~w(coordinator login pair)

    Enum.map(types, &{:issue_type, &1, Values}) ++ Enum.map(kinds, &{:session_kind, &1, Values})
  end
end
