defmodule ArchetoCli.Cmd.Doctor.LegacyNames do
  @moduledoc """
  `archeto doctor`'s legacy-name audit: what an install still carries under a name
  the product has moved off (rename bridge, bd-nq9fkd; `docs/rename/archeto.md`).

  It only ever reports a `:warn`: every legacy spelling listed here still works
  (the env chain, the data-home fallback, the MCP server name is just a client
  config key), so a leftover is advice, never a failure. Four kinds:

    * **env vars**: any `ARBITER_*` operator variable and the `ARB_*` variables
      `Archeto.Env` reads through its deprecated fallback. The worker contract
      (`ARB_TOKEN`, `ARB_HOST`, `ARB_WORKSPACE`, `ARB_ROLE`, `ARB_WORKER_*`,
      `ARB_NODE_*`, ..., `ARBITER_MCP_TOKEN`) is frozen for good and never listed;
    * **data-home paths**: `~/.arbiter` (a real directory, or the compat symlink
      a migration leaves behind);
    * **MCP server names**: an `arbiter` or `wardmast` entry under `mcpServers` in a
      project `.mcp.json`, a `[mcp_servers.<name>]` table in Codex's `config.toml`
      (`archeto install mcp --migrate` rewrites them);
    * **`.claude` allowlists**: `mcp__arbiter__*` / `mcp__wardmast__*` entries in `settings.json` /
      `settings.local.json`, in the home and in each project directory.

  The hint is built from the kinds actually found and names no new spelling: the
  `ARCHETO_*` / `~/.archeto` switch is a later release's job (R5), and a
  pre-bridge release (a rollback) ignores it.

  Tests pass `:env`, `:home` and `:project_dirs`, or `:absent` (what `CliCase`
  does through `Process.get(:legacy_names_probe)`) to switch it off.
  """

  alias ArchetoCli.Cmd.Doctor.Checks.Result

  @name "legacy names"

  # `ARB_<X>` names that are operator configuration (`Archeto.Env` reads them
  # through the deprecated chain). Every other `ARB_*` is the worker contract.
  @operator_suffixes ~w(
    DATA_HOME PORT BIND_ADDRESS BOUNDARY_MODE FIPS RELEASE_REPO UPDATE_FEED SERVER_LOG
    SECRET_CACHE_TTL SESSIONS_ROOT SOCKET_ROOT DASHBOARD_TAILSCALE_LOGINS
    DASHBOARD_TRUST_LOOPBACK API_MAX_CONCURRENCY BACKUP_DEST BACKUP_SRC INSTALL_BIN
    INTERNAL_REGISTRY NPM_REGISTRY GITHUB_API WORKER_MEMORY_MAX TOKEN_DEFAULT_TTL
    COORDINATOR_SESSION_DIRS CLOAK_KEY CLOAK_KEY_REF CLOAK_KEY_OLD CLOAK_KEY_OLD_REF
    CLOAK_KEY_GENERATION
  )

  # Frozen forever (the worker contract), even though it spells a legacy prefix.
  @frozen_env ~w(ARBITER_MCP_TOKEN ARBITER_TRANSCRIPTS_DIR)

  # The server names the product has had before `archeto`; `archeto install mcp
  # --migrate` moves a config off either.
  @legacy_mcp_names ["arbiter", "wardmast"]

  @spec check() :: Result.t()
  def check, do: check(Process.get(:legacy_names_probe, :live))

  @spec check(:live | :absent | keyword()) :: Result.t()
  def check(:absent), do: %Result{name: @name, status: :na, detail: "not checked"}

  def check(:live), do: check([])

  def check(opts) when is_list(opts) do
    env = Keyword.get_lazy(opts, :env, &System.get_env/0)
    home = Keyword.get_lazy(opts, :home, &System.user_home!/0)
    projects = Keyword.get_lazy(opts, :project_dirs, fn -> [File.cwd!()] end)

    env_vars = env_leftovers(env)

    {data_home_kind, data_home} = home_paths(home)
    mcp = mcp_json(projects) ++ codex_config(home)
    allow = allowlists(home, projects)

    findings = Enum.map(env_vars, &"env var #{&1}") ++ data_home ++ mcp ++ allow

    build(findings, env_vars, data_home_kind, mcp != [], allow != [])
  end

  defp build([], _env_vars, _kind, _mcp?, _allow?) do
    %Result{name: @name, status: :ok, detail: "no legacy-name leftovers found"}
  end

  defp build(findings, env_vars, data_home_kind, mcp?, allow?) do
    %Result{
      name: @name,
      status: :warn,
      detail:
        "#{length(findings)} legacy-name leftover(s), all still accepted for now: " <>
          Enum.join(findings, "; "),
      hint: hint(env_vars, data_home_kind, mcp?, allow?)
    }
  end

  defp hint(env_vars, data_home_kind, mcp?, allow?) do
    env =
      if env_vars == [],
        do: [],
        else: ["move #{Enum.join(env_vars, ", ")} to the current WARDMAST_ prefix"]

    data_home =
      case data_home_kind do
        :symlink -> ["remove the ~/.arbiter compat symlink once nothing reads it"]
        :directory -> ["run scripts/migrate-from-arbiter.sh to move ~/.arbiter to the data home"]
        :none -> []
      end

    mcp =
      if mcp?,
        do: [
          "run `archeto install mcp --migrate` to rename the `wardmast` MCP server entries " <>
            "(`--from arbiter` for the older name)"
        ],
        else: []

    allow =
      if allow?,
        do: [
          "`archeto install mcp --migrate` also renames the mcp__<old name>__* allowlist entries"
        ],
        else: []

    Enum.join(
      env ++
        data_home ++
        mcp ++
        allow ++
        [
          "see #{ArchetoCli.Version.doc_url("docs/rename/archeto.md")} for the plan and the shim retirement dates"
        ],
      "; "
    )
  end

  # -- env vars -----------------------------------------------------------------------

  defp env_leftovers(env) do
    env
    |> Map.keys()
    |> Enum.filter(&legacy_env?/1)
    |> Enum.sort()
  end

  defp legacy_env?(name) when name in @frozen_env, do: false

  defp legacy_env?("ARBITER_" <> _), do: true

  defp legacy_env?("ARB_" <> rest), do: rest in @operator_suffixes

  defp legacy_env?(_), do: false

  # -- data home ----------------------------------------------------------------------

  defp home_paths(home) do
    path = Path.join(home, ".arbiter")

    case File.lstat(path) do
      {:ok, %File.Stat{type: :symlink}} ->
        {:symlink, ["data-home path #{path} (a compat symlink)"]}

      {:ok, %File.Stat{type: :directory}} ->
        {:directory, ["data-home path #{path}"]}

      _ ->
        {:none, []}
    end
  end

  # -- MCP server names ---------------------------------------------------------------

  defp mcp_json(projects) do
    for dir <- projects,
        file = Path.join(dir, ".mcp.json"),
        %{"mcpServers" => %{} = servers} <- [read_json(file)],
        name <- @legacy_mcp_names,
        Map.has_key?(servers, name),
        do: "MCP server `#{name}` in #{file}"
  end

  defp codex_config(home) do
    file = Path.join([home, ".codex", "config.toml"])

    case File.read(file) do
      {:ok, body} ->
        for name <- @legacy_mcp_names,
            Regex.match?(~r/^\s*\[mcp_servers\.("?)#{Regex.escape(name)}\1[\].]/m, body),
            do: "MCP server `#{name}` in #{file}"

      _ ->
        []
    end
  end

  defp allowlists(home, projects) do
    dirs = [Path.join(home, ".claude") | Enum.map(projects, &Path.join(&1, ".claude"))]

    for dir <- Enum.uniq(dirs),
        file <- ["settings.json", "settings.local.json"],
        path = Path.join(dir, file),
        %{} = settings <- [read_json(path)],
        name <- @legacy_mcp_names,
        entry = "mcp__#{name}__",
        allowed?(settings, entry),
        do: "#{entry}* allowlist entries in #{path}"
  end

  defp allowed?(settings, prefix) do
    permissions = settings["permissions"] || %{}

    ["allow", "deny", "ask"]
    |> Enum.flat_map(&List.wrap(permissions[&1]))
    |> Enum.any?(&(is_binary(&1) and String.starts_with?(&1, prefix)))
  end

  defp read_json(path) do
    with {:ok, body} <- File.read(path),
         {:ok, %{} = decoded} <- Jason.decode(body) do
      decoded
    else
      _ -> nil
    end
  end
end
