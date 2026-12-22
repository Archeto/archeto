defmodule ArchetoCli.LocalServer do
  @moduledoc """
  Which data home, and which port, the server on this machine uses when no
  variable says (bd-pc2vz2).

  The desktop app keeps its data where `Archeto.Env.desktop_data_home/2` says
  (`~/Library/Application Support/Wardmast` on macOS), not necessarily in the
  server's own default (`~/.archeto`), and takes a free port when 4848 is
  busy. It records the running release in `<data home>/desktop-release.json`.

  The data home, first match wins:

    1. a variable (`WARDMAST_DATA_HOME`, `ARB_DATA_HOME`, ...);
    2. the default home (`Archeto.Env.default_data_home/1`) when it holds an
       install: a database, an env file, a `current` release or a desktop
       release record;
    3. the desktop app's home, when it exists;
    4. the default home.

  The port is that of a live desktop release recorded in that home. Another
  install in the default home therefore keeps the CLI on its own server;
  `arb doctor`'s data-home check reports the desktop release running beside it.

  Step 3 is for finding a server. Writing an install (`arb server deploy`,
  `install_home/0`) takes the desktop app's home only while the app runs there:
  a directory a closed or removed app left behind is no place for a new server,
  and `arb install service` would not look in it.

  `config :archeto_cli, :local_server` is the test seam: `:user_home`, `:os`,
  `:runtime_dir` (`ArchetoCli.OperatorSocket`) and `desktop?: false`.
  """

  alias Archeto.{Env, Footprint}
  alias ArchetoCli.ProcessProbe

  @record "desktop-release.json"
  @shell_record "desktop-install.json"
  @database "arbiter.sqlite3"

  @typedoc "A desktop release that is running now."
  @type release :: %{home: String.t(), pid: pos_integer(), port: pos_integer()}

  @spec data_home() :: String.t()
  def data_home, do: Env.explicit_data_home() || unnamed_data_home()

  @doc """
  The home `arb server deploy` writes to: `data_home/0`, except that the desktop
  app's home, when no variable names it, takes an install only while the app
  (its shell or its release) runs there. Otherwise `default_install_home/0`.
  """
  @spec install_home() :: String.t()
  def install_home, do: Env.explicit_data_home() || unnamed_install_home()

  @doc """
  `Archeto.Env.data_home/0`, under this module's user home: where a new server
  install goes (`arb install service`).
  """
  @spec default_install_home() :: String.t()
  def default_install_home,
    do: Env.explicit_data_home() || Env.default_data_home(user_home())

  @doc "Every home a server's files may be in, `data_home/0` first."
  @spec data_homes() :: [String.t()]
  def data_homes do
    case Env.explicit_data_home() do
      nil -> Enum.uniq([unnamed_data_home() | default_homes()])
      named -> [named]
    end
  end

  @doc "`http://127.0.0.1:<port>`: `WARDMAST_PORT`, else a live desktop release's, else 4848."
  @spec default_base_url() :: String.t()
  def default_base_url do
    with port when port in [nil, ""] <- Env.get("WARDMAST_PORT"),
         %{port: recorded} <- release_in(data_home()) do
      "http://127.0.0.1:#{recorded}"
    else
      _ -> Env.default_base_url()
    end
  end

  @doc """
  A desktop release running anywhere the app or the CLI would keep one, even
  where a variable points the CLI elsewhere; `data_home/0`'s first.
  """
  @spec running_release() :: release() | nil
  def running_release do
    Enum.find_value(Enum.uniq([data_home() | default_homes()]), &release_in/1)
  end

  # The server's default home, then the desktop app's.
  defp default_homes do
    home = user_home()

    desktop =
      if Keyword.get(seam(), :desktop?, true),
        do: [Env.desktop_data_home(home, Keyword.get_lazy(seam(), :os, &:os.type/0))],
        else: []

    Enum.uniq([Env.default_data_home(home) | desktop])
  end

  defp unnamed_data_home do
    case default_homes() do
      [default, desktop] ->
        if not installed?(default) and File.dir?(desktop), do: desktop, else: default

      [default] ->
        default
    end
  end

  defp unnamed_install_home do
    home = unnamed_data_home()
    default = default_install_home()

    if home == default or app_running?(home), do: home, else: default
  end

  # The shell outlives a release it is restarting, so a deploy's home does not
  # move while the release is down.
  defp app_running?(home), do: release_in(home) != nil or shell_in?(home)

  defp shell_in?(home) do
    with {:ok, body} <- File.read(Path.join(home, @shell_record)),
         {:ok, %{"shell_pid" => pid} = record} <- Jason.decode(body) do
      live?(pid, record["shell_start"])
    else
      _ -> false
    end
  end

  # An empty (or log-only) `~/.archeto` is not an install.
  defp installed?(home) do
    markers =
      [@database, @record, "current"] ++
        Enum.map(Footprint.generations(), &Footprint.env_file_name/1)

    Enum.any?(markers, &match?({:ok, _}, File.lstat(Path.join(home, &1))))
  end

  # The live release `home` records, or nil.
  defp release_in(home) do
    with {:ok, body} <- File.read(Path.join(home, @record)),
         {:ok, %{"pid" => pid, "port" => port} = record} <- Jason.decode(body),
         true <- is_integer(port) and port > 0 and port <= 65_535,
         true <- live?(pid, record["start_time"]) do
      %{home: home, pid: pid, port: port}
    else
      _ -> nil
    end
  end

  # A pid of 1 or less is no desktop process, and a recorded start time must
  # still match (the pid may have been reused).
  defp live?(pid, recorded) when is_integer(pid) and pid > 1 do
    started = ProcessProbe.start_time(pid)
    is_binary(started) and recorded in [nil, started]
  end

  defp live?(_pid, _recorded), do: false

  defp user_home, do: Keyword.get_lazy(seam(), :user_home, &System.user_home!/0)

  defp seam, do: Application.get_env(:archeto_cli, :local_server, [])
end
