defmodule Archeto.Env do
  @moduledoc """
  The one place Archeto reads operator-facing environment variables.

  The project was renamed from Arbiter to Archeto (bd-42q5vm). Operator
  config used to live in `ARB_*` / `ARBITER_*` variables; it now lives in
  `WARDMAST_*`. For one release the old spellings keep working:

    1. `WARDMAST_<NAME>` wins when set.
    2. else `ARB_<NAME>`, then `ARBITER_<NAME>`, with a **one-time**
       deprecation warning per legacy variable per VM.

  Call sites always pass the *new* name (`Archeto.Env.get("WARDMAST_DATA_HOME")`)
  and never spell a fallback themselves; deleting the shim next release is a
  change to this file only.

  Like `System.get_env/1`, a variable that is set but empty is a set value.

  ## What is deliberately not routed through here

  Variables the server *exports to* workers, pods and the `arb` CLI
  (`ARB_TOKEN`, `ARB_HOST`, `ARB_WORKSPACE`, `ARB_WORKER_BEAD_ID`,
  `ARB_SESSION_*`, `ARB_GIT_TOKEN`, `ARBITER_MCP_TOKEN`, the `ARB_NODE_*` /
  `ARB_BRIDGE_*` pod contract, ...) are a wire contract with the CLI, the MCP
  server, the Helm chart and install scripts — separate tickets own those.
  Renaming them here would break running workers against an older `arb`.

  `config/runtime.exs` calls `Archeto.Env.get/2` directly (this app is a
  dependency of the release, so it is available when runtime config is
  evaluated); there is no second copy of the precedence rule.

  Dependency-free on purpose (lives in `:archeto_release_env`), so the
  server and the escript can share it.
  """

  require Logger

  @prefix "WARDMAST_"
  @archeto_prefix "ARCHETO_"
  @legacy_prefixes ["ARB_", "ARBITER_"]

  @doc "The deprecated spellings of a `WARDMAST_*` name, in lookup order."
  @spec legacy_names(String.t()) :: [String.t()]
  def legacy_names(@prefix <> rest), do: Enum.map(@legacy_prefixes, &(&1 <> rest))
  def legacy_names(@archeto_prefix <> rest), do: Enum.map(@legacy_prefixes, &(&1 <> rest))

  def legacy_names(name) do
    raise ArgumentError, "expected a #{@prefix}-prefixed variable name, got: #{inspect(name)}"
  end

  @doc """
  The `ARCHETO_*` spelling of a `WARDMAST_*` (or already `ARCHETO_*`) name.

  Rename bridge (bd-nq9fkd, `docs/rename/archeto.md`): the product is being
  renamed Archeto -> Archeto. `ARCHETO_<NAME>` is read first, then
  `WARDMAST_<NAME>`, `ARB_<NAME>`, `ARBITER_<NAME>`. Call sites keep passing
  their `WARDMAST_*` name; nothing changes for them until the internals rename.
  """
  @spec archeto_name(String.t()) :: String.t()
  def archeto_name(@archeto_prefix <> _ = name), do: name
  def archeto_name(@prefix <> rest), do: @archeto_prefix <> rest

  def archeto_name(name) do
    raise ArgumentError, "expected a #{@prefix}-prefixed variable name, got: #{inspect(name)}"
  end

  @doc """
  The value of `name` (a `WARDMAST_*` variable), falling back to its legacy
  spellings, else `default`. `ARCHETO_<NAME>` wins over all of them.
  """
  @spec get(String.t(), String.t() | nil) :: String.t() | nil
  def get(name, default \\ nil) do
    case fetch(name) do
      {:ok, value} -> value
      :error -> default
    end
  end

  @doc "Like `get/2`, reading from an explicit env map instead of the OS environment."
  @spec get_from(%{optional(String.t()) => String.t()}, String.t(), String.t() | nil) ::
          String.t() | nil
  def get_from(env, name, default \\ nil) when is_map(env) do
    case fetch_from(env, name) do
      {:ok, value} -> value
      :error -> default
    end
  end

  @doc "`{:ok, value}` when `name` or a legacy spelling is set, else `:error`."
  @spec fetch(String.t()) :: {:ok, String.t()} | :error
  def fetch(name), do: lookup(name, &System.get_env/1)

  @doc "Like `fetch/1`, reading from an explicit env map."
  @spec fetch_from(%{optional(String.t()) => String.t()}, String.t()) ::
          {:ok, String.t()} | :error
  def fetch_from(env, name) when is_map(env), do: lookup(name, &Map.get(env, &1))

  @doc "The value, or raises `System.EnvError` naming the new variable."
  @spec fetch!(String.t()) :: String.t()
  def fetch!(name) do
    case fetch(name) do
      {:ok, value} -> value
      :error -> raise System.EnvError, env: name
    end
  end

  @doc """
  `System.get_env/1` for a name that may or may not be an Archeto variable: a
  `WARDMAST_*` name gets the legacy fallback, any other name (a user-chosen
  `env:` credential such as `GITHUB_TOKEN`) is read as-is.
  """
  @spec read(String.t()) :: String.t() | nil
  def read(@prefix <> _ = name), do: get(name)
  def read(@archeto_prefix <> _ = name), do: get(name)
  def read(name), do: System.get_env(name)

  @pod_mode_truthy ~w(1 true TRUE True yes on)

  @doc """
  Whether `WARDMAST_POD_MODE` is switched on (K8S-14, bd-7n30mb): the process runs as the
  Archeto server pod on Kubernetes, where the image is the release. Read by the server
  (`Archeto.PodMode`) and by the `arb` CLI, which refuses to deploy or self-update there.
  `env` is an explicit map for tests; the default is the OS environment.
  """
  @spec pod_mode?(%{optional(String.t()) => String.t()} | nil) :: boolean()
  def pod_mode?(env \\ nil) do
    value = if is_map(env), do: get_from(env, "WARDMAST_POD_MODE"), else: get("WARDMAST_POD_MODE")
    value in @pod_mode_truthy
  end

  @doc """
  Why a deploy or self-update is refused in pod mode; one sentence shared by the server
  (`Archeto.PodMode.update_refusal/0`) and the CLI. The chart-specific upgrade wording
  belongs to the K8S deploy and doctor work (bd-d7mksj), not here.
  """
  @spec pod_mode_update_refusal() :: String.t()
  def pod_mode_update_refusal do
    "this server runs in pod mode (Kubernetes): the image is the release, so it does not " <>
      "deploy or update itself. Roll out a new image tag through your chart or deployment tooling."
  end

  @default_port 4848

  @doc """
  The one place the Archeto port is decided: `WARDMAST_PORT` (legacy
  `ARB_PORT`/`ARBITER_PORT`), default 4848. The `arb` client default, `arb
  doctor`, the MCP URL and the `.mcp.json` rendering derive from this.

  Deliberately NOT the bare `PORT`: host workers get a task-scoped `PORT` for
  their own dev server, and operator shells export `PORT` for unrelated apps,
  so the client must never aim at it. Only the server's own bind
  (`server_port/0`) also honours `PORT`. An unset, empty or non-numeric value
  means the default.
  """
  @spec port() :: pos_integer()
  def port, do: parse_port(get(@prefix <> "PORT")) || @default_port

  @doc """
  The port the server binds: `WARDMAST_PORT`, else the conventional `PORT`
  (Phoenix/PaaS), else 4848. Server-side only (`config/runtime.exs`).
  """
  @spec server_port() :: pos_integer()
  def server_port do
    parse_port(get(@prefix <> "PORT")) || parse_port(System.get_env("PORT")) || @default_port
  end

  defp parse_port(value) when is_binary(value) do
    case Integer.parse(value) do
      {port, ""} when port > 0 -> port
      _ -> nil
    end
  end

  defp parse_port(_), do: nil

  @doc "The loopback base URL for `port/0` (the `arb` client's default host)."
  @spec default_base_url() :: String.t()
  def default_base_url, do: "http://127.0.0.1:#{port()}"

  @data_home_dirname ".archeto"

  @doc """
  The one place the Archeto data home is decided (bd-88syir). Every default
  that lives under it — the SQLite DB, `wardmast.pid`, `wardmast.env`, the
  accounts / previews / images / memory / log roots, `run/`, `releases/`,
  `current` — derives from this, on the server and in the `arb` escript alike.

  Precedence, first non-empty wins:

    1. `config :archeto, :data_dir` (the test seam; never set outside tests);
    2. `ARCHETO_DATA_HOME`, then `WARDMAST_DATA_HOME`, then the legacy
       `ARB_DATA_HOME` / `ARBITER_DATA_HOME` via the shim in `get/2`;
    3. `default_data_home/1`: `<user home>/.archeto` when that directory
       exists, else `.wardmast`, else `.arbiter`, else `.archeto` (a fresh
       install starts on the Archeto name from the install-footprint
       release, R5; `scripts/migrate-to-archeto.sh` moves an existing one).

  The result is an absolute, expanded path (`~` expands against `$HOME`).
  Empty values count as unset, so `WARDMAST_DATA_HOME=` falls through.

  Deliberately **never** `ARB_HOME` (ambient: the source checkout in dev mode,
  exported into every worker) and never `WARDMAST_HOME`.

  `rel/env.sh.eex` resolves the same chain in shell (between its
  `data-home:begin` / `data-home:end` markers); a test in `:archeto` pins the
  two together, so change both or neither.

  Raises when no variable is set and the user home cannot be determined.
  """
  @spec data_home() :: String.t()
  def data_home do
    case configured_data_home() do
      dir when is_binary(dir) -> Path.expand(dir)
      nil -> default_data_home(System.user_home!())
    end
  end

  @doc """
  The data home a variable names (`ARCHETO_DATA_HOME`, `WARDMAST_DATA_HOME`,
  the legacy spellings, or the `:data_dir` test seam), expanded; `nil` when
  nothing does and `data_home/0` would fall back to a default.
  """
  @spec explicit_data_home() :: String.t() | nil
  def explicit_data_home do
    case configured_data_home() do
      dir when is_binary(dir) -> Path.expand(dir)
      nil -> nil
    end
  end

  @doc """
  Where the desktop app keeps its data when no variable says otherwise, for a
  user `home` on `os` (an `:os.type/0` value): `default_for` in
  `desktop/shell-core/src/data_home.rs`, which a test reads so the two cannot
  drift. The `arb` CLI looks here for a server the app started (bd-pc2vz2);
  the server never does (the app hands it `WARDMAST_DATA_HOME`).
  """
  @spec desktop_data_home(String.t(), {atom(), atom()}) :: String.t()
  def desktop_data_home(home, {:unix, :darwin}),
    do: Path.join([home, "Library", "Application Support", "Wardmast"])

  def desktop_data_home(home, _os), do: Path.join(home, ".wardmast")

  @doc """
  The data home when no variable names one: `<home>/.archeto` if it is a
  directory (a symlink to one counts), else `<home>/.wardmast`, else
  `<home>/.arbiter`, else `<home>/.archeto`.
  """
  @spec default_data_home(String.t()) :: String.t()
  def default_data_home(home) when is_binary(home) do
    Enum.find_value([".archeto", ".wardmast", ".arbiter"], fn dirname ->
      path = Path.join(home, dirname)
      File.dir?(path) && path
    end) || Path.join(home, @data_home_dirname)
  end

  @doc """
  The data home another process resolves, given its environment `env` (a
  map of variable => value) and its user home `home`: the chain of
  `data_home/0` without the `:data_dir` test seam. Empty values count as
  unset, `~` and relative paths expand against `home` (a systemd user
  unit's working directory), and a legacy spelling logs no deprecation:
  it is not this VM's setting.

  `arb doctor` uses it to ask where an installed unit's server will look,
  without starting it (#1640: server, CLI and unit must agree).
  """
  @spec data_home_from(%{optional(String.t()) => String.t()}, String.t()) :: String.t()
  def data_home_from(env, home) when is_map(env) and is_binary(home) do
    names = [@archeto_prefix, @prefix | @legacy_prefixes] |> Enum.map(&(&1 <> "DATA_HOME"))

    case Enum.find_value(names, &non_empty(Map.get(env, &1))) do
      nil -> default_data_home(home)
      dir -> expand_against(dir, home)
    end
  end

  # `Path.expand/2` treats a leading `~` as this VM's home; expand it
  # against the other process's home instead.
  defp expand_against("~", home), do: Path.expand(home)
  defp expand_against("~/" <> rest, home), do: Path.expand(rest, home)
  defp expand_against(dir, home), do: Path.expand(dir, home)

  defp configured_data_home do
    seam =
      case Application.fetch_env(:archeto, :data_dir) do
        {:ok, dir} when is_binary(dir) and dir != "" -> dir
        _ -> nil
      end

    seam || env_data_home()
  end

  # Unlike `get/2`, an empty `WARDMAST_DATA_HOME` is "unset" and so does not
  # shadow `ARB_DATA_HOME` — what `rel/env.sh.eex`'s `${A:-${B:-...}}` does.
  defp env_data_home do
    case lookup(@prefix <> "DATA_HOME", &non_empty(System.get_env(&1))) do
      {:ok, dir} -> dir
      :error -> nil
    end
  end

  defp non_empty(""), do: nil
  defp non_empty(value), do: value

  @doc "Forget which deprecations were already logged. Test seam."
  @spec reset_warnings() :: :ok
  def reset_warnings do
    for {{__MODULE__, :warned, _} = key, _} <- :persistent_term.get(),
        do: :persistent_term.erase(key)

    :ok
  end

  defp lookup(@prefix <> rest = name, reader), do: lookup(name, rest, reader)
  defp lookup(@archeto_prefix <> rest = name, reader), do: lookup(name, rest, reader)
  defp lookup(name, _reader), do: legacy_names(name)

  # `ARCHETO_<rest>` first, then `WARDMAST_<rest>` (both current, no warning),
  # then the deprecated `ARB_` / `ARBITER_` spellings.
  defp lookup(name, rest, reader) do
    reader = &guard_service_link(&1, reader.(&1))

    case reader.(@archeto_prefix <> rest) || reader.(@prefix <> rest) do
      nil -> lookup_legacy(name, legacy_names(name), reader)
      value -> {:ok, value}
    end
  end

  # Kubernetes service links (`enableServiceLinks`) inject docker-style vars for a
  # Service named `archeto`: `ARCHETO_PORT=tcp://10.43.0.1:4950`, `ARCHETO_SERVICE_HOST`,
  # `ARCHETO_PORT_4950_TCP_ADDR`. Such a value is never operator config: skip it so the
  # next source wins, and warn once per variable.
  defp guard_service_link(_var, nil), do: nil

  defp guard_service_link(var, value) do
    if service_link_name?(var) and Regex.match?(~r{\A(tcp|udp)://}, value) do
      warn_service_link_once(var)
      nil
    else
      value
    end
  end

  defp service_link_name?(var) do
    String.ends_with?(var, ["_HOST", "_PORT"]) or String.contains?(var, ["_SERVICE_", "_PORT_"])
  end

  defp warn_service_link_once(var) do
    key = {__MODULE__, :warned, {:service_link, var}}

    unless :persistent_term.get(key, false) do
      :persistent_term.put(key, true)

      Logger.warning(
        "#{var} looks like a Kubernetes service link (tcp:// or udp:// value), not " <>
          "configuration; ignoring it. Set enableServiceLinks: false on the pod."
      )
    end
  end

  defp lookup_legacy(_name, [], _reader), do: :error

  defp lookup_legacy(name, [legacy | rest], reader) do
    case reader.(legacy) do
      nil ->
        lookup_legacy(name, rest, reader)

      value ->
        warn_once(legacy, name)
        {:ok, value}
    end
  end

  # `:global.trans/3` serialises concurrent first readers, so "once" holds under
  # a boot-time stampede too. It only runs on the legacy path, and only until
  # the first warning lands.
  defp warn_once(legacy, name) do
    key = {__MODULE__, :warned, legacy}

    unless :persistent_term.get(key, false) do
      :global.trans(
        {key, self()},
        fn ->
          unless :persistent_term.get(key, false) do
            :persistent_term.put(key, true)

            Logger.warning(
              "#{legacy} is deprecated and will stop working in the next release; " <>
                "set #{name} instead (#{name} wins if both are set)"
            )
          end
        end,
        [node()]
      )
    end

    :ok
  end
end
