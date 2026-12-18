defmodule Archeto.Footprint do
  @moduledoc """
  The install footprint's names on either side of the R5 move (release D
  "install footprint", `docs/migrate-to-archeto.md`): the data home's env file
  and server log, the systemd units, the launchd label, the checkout env file,
  the config dir and the worker login dirs. Dependency-free (it lives in
  `:archeto_release_env`) so the server and the escript resolve them alike.

  `scripts/migrate-to-archeto.sh` renames an install's Wardmast names to the
  Archeto ones, all together. An install it has not migrated keeps its
  Wardmast names, so every reader resolves **new first, the legacy name by
  what exists** (as #1804 did for the sessions root): the Archeto name when
  that file exists, else the Wardmast name when that one does, else the
  Archeto name (a fresh install starts on it). The service definitions follow
  the generation that is installed (`installed_generation/2`), so a re-run of
  `install service` on an un-migrated host rewrites `wardmast.service`, never
  a second unit next to it.

  Frozen, not renamed by R5: `arbiter.sqlite3`, `wardmast.pid` (the
  single-instance lock: an R4 and an R5 server must contend for one lock),
  `release.cookie`, `$XDG_RUNTIME_DIR/arbiter` and the `*_CLOAK_KEY` lines.

  A generation is `:archeto` (the R5 names) or `:legacy` (the Wardmast names an
  install keeps until it is moved).
  """

  @type generation :: :archeto | :legacy

  @current :archeto
  @legacy :legacy

  @doc "Every generation, the current one first."
  @spec generations() :: [generation(), ...]
  def generations, do: [@current, @legacy]

  @doc "The lowercase product name a generation's files are named after."
  @spec name(generation()) :: String.t()
  def name(:archeto), do: "archeto"
  def name(:legacy), do: "wardmast"

  @doc "The title-case product name (descriptions, `/Library/Logs/<Title>`)."
  @spec title(generation()) :: String.t()
  def title(:archeto), do: "Archeto"
  def title(:legacy), do: "Wardmast"

  @doc "The server's systemd unit, `<name>.service`."
  @spec unit_name(generation()) :: String.t()
  def unit_name(gen), do: name(gen) <> ".service"

  @doc "The logrotate oneshot service the timer starts."
  @spec logrotate_service_name(generation()) :: String.t()
  def logrotate_service_name(gen), do: name(gen) <> "-logrotate.service"

  @doc "The logrotate timer."
  @spec logrotate_timer_name(generation()) :: String.t()
  def logrotate_timer_name(gen), do: name(gen) <> "-logrotate.timer"

  @doc "The launchd label, `com.<name>.server`."
  @spec launchd_label(generation()) :: String.t()
  def launchd_label(gen), do: "com.#{name(gen)}.server"

  @doc "The LaunchAgent / LaunchDaemon plist file name."
  @spec plist_file_name(generation()) :: String.t()
  def plist_file_name(gen), do: launchd_label(gen) <> ".plist"

  @doc "The LaunchDaemon's log directory."
  @spec daemon_log_dir(generation()) :: String.t()
  def daemon_log_dir(gen), do: "/Library/Logs/" <> title(gen)

  @doc "The LaunchDaemon's default service account."
  @spec service_user(generation()) :: String.t()
  def service_user(gen), do: "_" <> name(gen)

  @doc "The env file in the data home (the unit's `EnvironmentFile`)."
  @spec env_file_name(generation()) :: String.t()
  def env_file_name(gen), do: name(gen) <> ".env"

  @doc "The server log under `<data home>/log`."
  @spec log_file_name(generation()) :: String.t()
  def log_file_name(gen), do: name(gen) <> ".log"

  @doc "A source checkout's env file (dev mode)."
  @spec checkout_env_file_name(generation()) :: String.t()
  def checkout_env_file_name(gen), do: "." <> name(gen) <> ".env"

  @doc """
  The start script a generation's service definitions exec under
  `current/bin/`. Every release since R2 ships both (`current/bin/wardmast` is
  the shim, `docs/rename/archeto.md`).
  """
  @spec release_script(generation()) :: String.t()
  def release_script(gen), do: name(gen)

  @doc """
  The generation installed in `dirs`: the first, new first, whose
  `file_name.(generation)` exists in one of them; `:archeto` when none does.
  """
  @spec installed_generation([String.t()], (generation() -> String.t())) :: generation()
  def installed_generation(dirs, file_name) when is_list(dirs) and is_function(file_name, 1) do
    Enum.find(generations(), @current, fn gen ->
      Enum.any?(dirs, &File.exists?(Path.join(&1, file_name.(gen))))
    end)
  end

  @doc "`<data home>/archeto.env`, else an existing `wardmast.env`, else `archeto.env`."
  @spec env_file(String.t()) :: String.t()
  def env_file(data_home), do: pick(data_home, &env_file_name/1, &File.exists?/1)

  @doc """
  The server log the service writes, `<data home>/log/archeto.log`, else an
  existing `log/wardmast.log`, else `archeto.log`. What the log rotator
  watches when no variable names the log (#1603).
  """
  @spec server_log(String.t()) :: String.t()
  def server_log(data_home),
    do: pick(Path.join(data_home, "log"), &log_file_name/1, &File.exists?/1)

  @doc "`<root>/.archeto.env`, else an existing `.wardmast.env`, else `.archeto.env`."
  @spec checkout_env_file(String.t()) :: String.t()
  def checkout_env_file(root), do: pick(root, &checkout_env_file_name/1, &File.exists?/1)

  @doc """
  `<config home>/archeto` (XDG config, e.g. `~/.config`), else an existing
  `wardmast` directory, else `archeto`.
  """
  @spec config_dir(String.t()) :: String.t()
  def config_dir(config_home), do: pick(config_home, &name/1, &File.dir?/1)

  @doc """
  A worker login dir (`worker-claude`, `worker-codex`, `worker-agy`, ...)
  under the cache home: `<cache>/archeto/<leaf>` when it exists, else
  `<cache>/arbiter/<leaf>` (where every release before R5 kept it) when that
  exists, else `<cache>/archeto/<leaf>`. Each provider's dir is resolved on its
  own; they hold provider logins, so a blind switch would log every worker out.
  """
  @spec worker_cache_dir(String.t(), String.t()) :: String.t()
  def worker_cache_dir(cache_home, leaf) do
    [current | _] = dirs = worker_cache_dirs(cache_home, leaf)
    Enum.find(dirs, current, &File.dir?/1)
  end

  @doc """
  Both places a worker login dir can be, current first:
  `[<cache>/archeto/<leaf>, <cache>/arbiter/<leaf>]`. After the move the old
  one is a link to the new (`scripts/migrate-to-archeto.sh`), so anything that
  must never be linked into a worker `$HOME` names both.
  """
  @spec worker_cache_dirs(String.t(), String.t()) :: [String.t()]
  def worker_cache_dirs(cache_home, leaf) do
    [Path.join([cache_home, "archeto", leaf]), Path.join([cache_home, "arbiter", leaf])]
  end

  @env_file_re ~r/\A(?:archeto|wardmast|arbiter)\.env(?:\..+)?\z/

  @doc """
  Every env file in `data_home`, of any generation, with the backups the
  migrate scripts leave (`*.env.pre-migrate`, `*.env.rolled-back`, ...):
  each can hold `SECRET_KEY_BASE` and the cloak key, so the worker jail masks
  all of them. Existing regular files only, sorted.
  """
  @spec env_files(String.t()) :: [String.t()]
  def env_files(data_home) do
    case File.ls(data_home) do
      {:ok, names} ->
        names
        |> Enum.filter(&Regex.match?(@env_file_re, &1))
        |> Enum.map(&Path.join(data_home, &1))
        |> Enum.filter(&File.regular?/1)
        |> Enum.sort()

      {:error, _} ->
        []
    end
  end

  defp pick(dir, file_name, exists?) do
    Enum.find_value(generations(), Path.join(dir, file_name.(@current)), fn gen ->
      path = Path.join(dir, file_name.(gen))
      exists?.(path) && path
    end)
  end
end
