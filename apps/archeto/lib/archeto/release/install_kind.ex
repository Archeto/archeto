defmodule Archeto.Release.InstallKind do
  @moduledoc """
  How this server was installed, when it runs inside the desktop app.

  The desktop shell records its own install in `<data-home>/desktop-install.json`
  at every launch (`{"kind": "appimage" | "macos-app" | "deb" | …, "release_dir":
  <the release bundled in the app>}`); only the shell knows its executable path
  and `$APPIMAGE`. No record means the server was not started by the shell.

  The in-app updater (`arb server deploy --app-update`, launched by
  `Archeto.Release.SelfDeploy`) may only touch an install nothing else manages:
  `appimage` and `macos-app`. A `.deb` belongs to apt; any other kind is a
  package we cannot reason about. For those `update_instructions/1` says how to
  update instead, and the dashboard shows that text rather than an Update button.

  The record outlives the shell (it is never removed, and on Linux the shell
  shares the data home with a CLI-started server that the service unit may
  manage), so a record alone proves nothing about *now*. `kind/0` therefore only
  reports it while the shell that wrote it is still running: the shell stores its
  own pid and that process's start time, and both must still match (a reused pid
  has a different start time). A record without a pid (an older shell) or of a
  dead shell reads as "not a desktop install", which keeps the server-install
  behaviour (`arb server deploy`, the Update button).

  Nor does a live shell make it a desktop install when a service manager owns the
  server: if `archeto.service` (systemd) or the `com.archeto.server` launchd job
  is installed (`wardmast.service` / `com.wardmast.server` on a host the R5 move
  has not reached), `service_managed?/0` is true and `kind/0` is nil, the same way
  `InstallGuard.check/1` refuses on `service_state == :managed`. The dashboard then
  keeps the server-install Update button (`arb server deploy`, which restarts the
  service) instead of sending the click down a path the CLI would refuse.

  The CLI keeps the same table (`ArchetoCli.Cmd.ReleaseDeploy.AppUpdate.InstallGuard`)
  because the CLI refuses on its own as well; this is the dashboard's view of it.
  """

  @updatable ["appimage", "macos-app"]

  @doc """
  The recorded install kind, or nil when there is no readable desktop record, the
  shell that wrote it is no longer running, or a service manager owns the server.
  """
  @spec kind() :: String.t() | nil
  def kind do
    case record() do
      %{"kind" => kind} = rec when is_binary(kind) and kind != "" ->
        if shell_running?(rec) and not service_managed?(), do: kind, else: nil

      _ ->
        nil
    end
  end

  @doc """
  Whether a service manager owns the server: the systemd unit or launchd plist of
  either install generation (`archeto.service` / `com.archeto.server`, or the
  pre-R5 `wardmast.service` / `com.wardmast.server` of a host not yet moved) is
  installed. Mirrors the CLI's
  `service_state() == :managed` by file presence (the server cannot shell out to
  `systemctl`/`launchctl` on every page render). The files checked come from
  `config :archeto, Archeto.Release.InstallKind, service_files: [...]` when set
  (tests), else the standard unit and plist locations.
  """
  @spec service_managed?() :: boolean()
  def service_managed? do
    Enum.any?(service_files(), &File.exists?/1)
  end

  defp service_files do
    case Application.get_env(:archeto, __MODULE__, [])[:service_files] do
      files when is_list(files) ->
        files

      _ ->
        home = System.user_home!()
        config_home = System.get_env("XDG_CONFIG_HOME") || Path.join(home, ".config")
        default_service_files(home, config_home)
    end
  end

  @doc false
  # The unit and plist paths of either install generation (`Archeto.Footprint`):
  # `archeto.service` / `com.archeto.server` after the R5 move, the
  # `wardmast.service` / `com.wardmast.server` of a host not yet moved.
  @spec default_service_files(Path.t(), Path.t()) :: [Path.t()]
  def default_service_files(home, config_home) do
    unit_dirs = [
      Path.join(config_home, "systemd/user"),
      "/etc/systemd/user",
      "/etc/systemd/system",
      "/usr/lib/systemd/user",
      "/usr/lib/systemd/system"
    ]

    Enum.flat_map(Archeto.Footprint.generations(), fn gen ->
      plist = Archeto.Footprint.plist_file_name(gen)

      Enum.map(unit_dirs, &Path.join(&1, Archeto.Footprint.unit_name(gen))) ++
        [
          Path.join([home, "Library/LaunchAgents", plist]),
          Path.join("/Library/LaunchDaemons", plist)
        ]
    end)
  end

  @doc "Whether the server was started by the desktop app."
  @spec desktop?() :: boolean()
  def desktop?, do: kind() != nil

  @doc "Whether the in-app updater may replace this install."
  @spec in_app_updatable?() :: boolean()
  def in_app_updatable?, do: kind() in @updatable

  @doc """
  How to update an install the in-app updater will not touch, or nil when it may
  (or when this is not a desktop install, whose way is `arb server deploy`).
  In pod mode (K8S-14) it is `Archeto.PodMode.update_instructions/1`: the image is the release,
  so it is the `helm upgrade` for `tag` (K8S-7).
  """
  @spec update_instructions(String.t() | nil) :: String.t() | nil
  def update_instructions(tag) do
    case kind() do
      nil ->
        if Archeto.PodMode.enabled?(), do: Archeto.PodMode.update_instructions(tag)

      k when k in @updatable ->
        nil

      "deb" ->
        file =
          if tag,
            do: "Archeto-#{tag}-linux-x86_64.deb",
            else: "Archeto-<version>-linux-x86_64.deb"

        "Installed from a .deb, so apt manages it: download #{file} from the release page " <>
          "and run `sudo apt install ./#{file}`."

      "rpm" ->
        file =
          if tag,
            do: "Archeto-#{tag}-linux-x86_64.rpm",
            else: "Archeto-<version>-linux-x86_64.rpm"

        "Installed from an .rpm, so dnf manages it: download #{file} from the release page " <>
          "and run `sudo dnf install ./#{file}`."

      other ->
        "Installed as #{inspect(other)}, which the app cannot update itself: download the new " <>
          "package from the release page and install it the way you installed this one."
    end
  end

  # The CLI launcher names inside a release, newest first.
  @cli_launchers ~w(archeto-cli ward)

  @doc """
  The CLI launcher to run the updater with: the one in `<data-home>/current` when a
  previous update installed a release there, else the one in the app's bundled
  release. nil when neither exists. A release's launcher is `bin/archeto-cli`
  (`bin/archeto` is the server's start script); a release from before the rename
  has it as `bin/ward`.
  """
  @spec cli_path() :: String.t() | nil
  def cli_path do
    home = Archeto.Env.data_home()

    [Path.join(home, "current"), bundled_release_dir()]
    |> Enum.flat_map(fn
      dir when is_binary(dir) -> Enum.map(@cli_launchers, &Path.join([dir, "bin", &1]))
      _ -> []
    end)
    |> Enum.find(&File.regular?/1)
  end

  defp bundled_release_dir do
    case record() do
      %{"release_dir" => dir} when is_binary(dir) and dir != "" -> dir
      _ -> nil
    end
  end

  # Mirrors `ArchetoCli.Cmd.ReleaseDeploy.AppUpdate.InstallGuard.shell_running?/0`
  # (the CLI is a separate escript and cannot share this module).
  defp shell_running?(%{"shell_pid" => pid} = rec) when is_integer(pid) do
    pid > 1 and pid_alive?(pid) and same_process?(pid, rec["shell_start"])
  end

  defp shell_running?(_rec), do: false

  # Signal 0 only checks that the process exists.
  defp pid_alive?(pid) do
    match?({_, 0}, System.cmd("kill", ["-0", Integer.to_string(pid)], stderr_to_stdout: true))
  rescue
    _ -> false
  end

  defp same_process?(pid, recorded) when is_binary(recorded) do
    case start_time(pid) do
      nil -> true
      now -> now == recorded
    end
  end

  defp same_process?(_pid, _other), do: true

  # Mirrors the shell's `release_lock::start_time`: field 22 of /proc/<pid>/stat
  # on Linux, `ps -o lstart=` elsewhere.
  defp start_time(pid) do
    case File.read("/proc/#{pid}/stat") do
      {:ok, stat} -> proc_start_time(stat)
      {:error, _} -> ps_start_time(pid)
    end
  end

  # `pid (comm) state ppid …`: comm may contain ')', so split on the last one;
  # what follows starts at field 3 (state), so starttime is its 20th word.
  defp proc_start_time(stat) do
    case stat |> String.reverse() |> String.split(")", parts: 2) do
      [rest_rev, _] -> rest_rev |> String.reverse() |> String.split() |> Enum.at(19)
      _ -> nil
    end
  end

  defp ps_start_time(pid) do
    case System.cmd("ps", ["-o", "lstart=", "-p", Integer.to_string(pid)],
           env: [{"LC_ALL", "C"}],
           stderr_to_stdout: true
         ) do
      {out, 0} -> if String.trim(out) == "", do: nil, else: String.trim(out)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp record do
    with {:ok, body} <- File.read(Path.join(Archeto.Env.data_home(), "desktop-install.json")),
         {:ok, %{} = map} <- Jason.decode(body) do
      map
    else
      _ -> %{}
    end
  end
end
