defmodule Archeto.MCP.AgentConfig.Claude do
  @moduledoc """
  Claude Code's `Archeto.MCP.AgentConfig` adapter (Phase 1).

  Writes a per-spawn `.mcp.json` into the worker's worktree declaring the
  Archeto MCP server as a remote HTTP server with the spawn's scope token in a
  bearer header:

      {
        "mcpServers": {
          "archeto": {
            "type": "http",
            "url": "http://127.0.0.1:4848/mcp",
            "headers": { "Authorization": "Bearer <scope-token>" }
          }
        }
      }

  Claude Code auto-loads `.mcp.json` from the working directory. (Known cosmetic
  quirk: the `/mcp` dialog shows header-bearer HTTP servers as "not
  authenticated" even when the token works — the auth indicator only tracks
  OAuth state. The connection and tool calls still authenticate.)

  ## A repo that tracks its own `.mcp.json` (GH #1448)

  Its file is never written. The config goes to `.arbiter/mcp.json` (excluded,
  `0600`) and the spawn names it with `--mcp-config`; Claude Code still loads
  the repo's `.mcp.json` servers from the working directory. `config_path/1` is
  where the config is for a worktree: every reader of it asks there.
  """

  @behaviour Archeto.MCP.AgentConfig

  alias Archeto.MCP.AgentConfig

  @filename ".mcp.json"
  @fallback ".arbiter/mcp.json"

  @impl true
  def write_mcp_config(worktree, opts) when is_binary(worktree) do
    json = Jason.encode!(config_map(opts), pretty: true)

    if AgentConfig.project_owned?(worktree, @filename) do
      :ok = AgentConfig.restore_overwritten(worktree, @filename, &generated?(&1, opts))
      write_fallback(worktree, json)
    else
      File.write(Path.join(worktree, @filename), json)
    end
  end

  @doc """
  Where this worktree's config goes: `.mcp.json`, or `.arbiter/mcp.json` when
  the repo owns `.mcp.json`.
  """
  @spec config_path(Path.t()) :: Path.t()
  def config_path(worktree) when is_binary(worktree) do
    name = if AgentConfig.project_owned?(worktree, @filename), do: @fallback, else: @filename
    Path.join(worktree, name)
  end

  # `0600` before the token goes in; `File.write/2` keeps an existing mode.
  defp write_fallback(worktree, json) do
    path = Path.join(worktree, @fallback)

    with false <- AgentConfig.project_owned?(worktree, @fallback),
         :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, ""),
         :ok <- File.chmod(path, 0o600) do
      File.write(path, json)
    else
      true -> {:error, :tracked_config}
      {:error, _} = error -> error
    end
  end

  # The shape `config_map/1` produces (our server alone), whatever its token.
  defp generated?(content, opts) do
    name = Keyword.get(opts, :server_name, "archeto")

    case Jason.decode(content) do
      {:ok, %{"mcpServers" => %{^name => server} = servers} = found} ->
        map_size(found) == 1 and map_size(servers) == 1 and
          match?(
            %{"type" => "http", "headers" => %{"Authorization" => "Bearer " <> _}},
            server
          )

      _ ->
        false
    end
  end

  @doc """
  The `.mcp.json` content as a (string-keyed) map. Exposed for tests / inspection.
  Requires `:mcp_url` and `:scope_token`; `:server_name` defaults to `"archeto"`.
  """
  @spec config_map(keyword()) :: map()
  def config_map(opts) do
    url = Keyword.fetch!(opts, :mcp_url)
    token = Keyword.fetch!(opts, :scope_token)
    name = Keyword.get(opts, :server_name, "archeto")

    %{
      "mcpServers" => %{
        name => %{
          "type" => "http",
          "url" => url,
          "headers" => %{"Authorization" => "Bearer " <> token}
        }
      }
    }
  end

  @doc "The default config filename written into the worktree (`.mcp.json`)."
  @spec filename() :: String.t()
  def filename, do: @filename

  @doc "Patterns to add to `.git/info/exclude` so `git add -A` never stages these files."
  @spec gitignore_paths() :: [String.t()]
  def gitignore_paths, do: [@filename, @fallback]
end
