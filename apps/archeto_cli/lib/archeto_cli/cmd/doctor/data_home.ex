defmodule ArchetoCli.Cmd.Doctor.DataHome do
  @moduledoc """
  `archeto doctor`'s data-home split-brain check (bd-dt5f6c; #1640 / #1643 /
  #1645).

  A wrong data home means a wrong (empty) database, and nothing else says so.
  Four views of the home are compared:

    * the CLI's `ArchetoCli.LocalServer.data_home/0`;
    * the home the installed plist / unit pins: `ARCHETO_DATA_HOME`, else
      `WARDMAST_DATA_HOME`, else the legacy `ARB_DATA_HOME` /
      `ARBITER_DATA_HOME` (the server's own order, an empty value unset;
      a unit's drop-ins apply after it, `%h` is the user home); no pin at all
      is a legacy install and warns;
    * the running server's own home (`GET /api/server/platform`:
      `data_home`, `database_path`, `pid_file_path`);
    * where `<home>/current` points (it must live inside the home).

  Any disagreement is `:fail`, naming both paths and the fix. Paths that differ
  only through a symlink are one directory: the R5 move
  (`scripts/migrate-to-archeto.sh`) leaves `~/.wardmast` as a symlink to
  `~/.archeto`, so a view still spelled `~/.wardmast` reaches the same
  database. That is a `:warn` (move it to the real path before the symlink is
  retired), not a split brain. A live database outside the home (an explicit
  `DATABASE_PATH`) is allowed but `:warn`ed.

  A desktop app release running with a home other than the CLI's (bd-pc2vz2)
  is `:fail`: the CLI is not looking at the server that is running. Beside a
  reachable server with another home it is only a `:warn` (two installs).

  Options (all optional; tests pass fixtures): `:cli_home`, `:unit_file`
  (path or `nil`), `:server` (map or `nil` when unreachable), `:current_target`,
  `:user_home` (what a unit's `%h` stands for), `:desktop` (the running desktop
  release, `ArchetoCli.LocalServer.release()`, or `nil`).
  """

  alias ArchetoCli.Client
  alias ArchetoCli.Cmd.Doctor.Checks.Result
  alias ArchetoCli.Cmd.ReleaseDeploy.ReleaseFiles
  alias ArchetoCli.LocalServer

  @name "data home"
  @fix "Re-run `archeto install service` from the shell whose ARCHETO_DATA_HOME " <>
         "(or WARDMAST_DATA_HOME) you want, then `archeto restart`."

  # The server's precedence (`Archeto.Env.data_home/0`), first non-empty wins.
  @pin_vars ~w(ARCHETO_DATA_HOME WARDMAST_DATA_HOME ARB_DATA_HOME ARBITER_DATA_HOME)

  # Symlink hops followed before giving up on a path (a loop).
  @max_links 40

  @spec check(keyword()) :: Result.t()
  def check(opts \\ []) do
    cli_home = Keyword.get_lazy(opts, :cli_home, &LocalServer.data_home/0) |> norm()
    unit_file = Keyword.get_lazy(opts, :unit_file, &installed_unit_file/0)
    server = Keyword.get_lazy(opts, :server, &fetch_server/0)
    user_home = Keyword.get_lazy(opts, :user_home, &System.user_home!/0)

    current =
      Keyword.get_lazy(opts, :current_target, fn ->
        ReleaseFiles.current_target(Path.join(cli_home, "current"))
      end)

    pin = pinned_home(unit_file, user_home)

    {pin_fail, pin_link} = pin_findings(pin, cli_home)
    {srv_fail, srv_link} = server_findings(server, pin, cli_home)

    desktop = Keyword.get_lazy(opts, :desktop, &LocalServer.running_release/0)
    {app_fail, app_warn} = desktop_findings(desktop, server, cli_home)

    failures = pin_fail ++ srv_fail ++ current_failures(current, cli_home)
    warnings = pin_link ++ srv_link ++ pin_warnings(pin) ++ db_warnings(server, pin, cli_home)

    build(
      failures ++ app_fail,
      warnings ++ app_warn,
      hint(failures ++ warnings, app_fail ++ app_warn, desktop),
      cli_home,
      server
    )
  end

  defp build([_ | _] = failures, warnings, hint, _cli_home, _server) do
    %Result{
      name: @name,
      status: :fail,
      detail: "data-home split-brain: " <> Enum.join(failures ++ warnings, "; "),
      hint: hint
    }
  end

  defp build([], [_ | _] = warnings, hint, _cli_home, _server) do
    %Result{name: @name, status: :warn, detail: Enum.join(warnings, "; "), hint: hint}
  end

  defp build([], [], _hint, cli_home, server) do
    %Result{
      name: @name,
      status: :ok,
      detail: "#{cli_home} (CLI, unit and server agree)" <> postgres_note(server)
    }
  end

  # The service fix for service findings, the variable for the desktop one.
  defp hint(service, app, desktop) do
    [
      service != [] && @fix,
      app != [] &&
        "To use the desktop app's server, set WARDMAST_DATA_HOME=\"#{desktop.home}\" " <>
          "(or unset the variable pointing elsewhere)."
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" ")
  end

  # `{failures, warnings}` for a desktop release running in another home.
  defp desktop_findings(nil, _server, _cli_home), do: {[], []}

  defp desktop_findings(%{home: home, pid: pid, port: port}, server, cli_home) do
    message =
      "the desktop app's server is running (pid #{pid}, port #{port}) with data home " <>
        "#{home} but the CLI resolves #{cli_home}"

    cond do
      real(home) == real(cli_home) -> {[], []}
      serves_another_home?(server, home) -> {[], [message]}
      true -> {[message], []}
    end
  end

  # The CLI reached a server that is not the desktop app's: two installs.
  defp serves_another_home?(%{"data_home" => srv}, home) when is_binary(srv),
    do: real(srv) != real(home)

  defp serves_another_home?(_server, _home), do: false

  # `{failures, same-through-a-symlink warnings}` for the unit's pin vs the CLI.
  defp pin_findings({:pinned, var, pin}, cli_home) do
    compare(
      pin,
      cli_home,
      "the installed service pins #{var}=#{pin} but the CLI resolves #{cli_home}"
    )
  end

  defp pin_findings(_, _), do: {[], []}

  defp pin_warnings(:legacy),
    do: [
      "the installed service pins no data home (ARCHETO_DATA_HOME / WARDMAST_DATA_HOME; " <>
        "legacy install); re-run `archeto install service`"
    ]

  defp pin_warnings(_), do: []

  defp server_findings(%{"data_home" => srv} = _server, pin, cli_home) when is_binary(srv) do
    {what, expected} =
      case pin do
        {:pinned, _var, p} -> {"the installed service pins", norm(p)}
        _ -> {"the CLI resolves", cli_home}
      end

    compare(srv, expected, "the running server uses data home #{srv} but #{what} #{expected}")
  end

  defp server_findings(_, _, _), do: {[], []}

  # The same path: nothing. The same directory through a symlink: a warning.
  # Anything else: the failure `message`.
  defp compare(a, b, message) do
    cond do
      norm(a) == norm(b) ->
        {[], []}

      real(a) == real(b) ->
        {[],
         [
           "#{norm(a)} and #{norm(b)} are the same directory through a symlink; " <>
             "point everything at #{real(b)} before the symlink is retired"
         ]}

      true ->
        {[message], []}
    end
  end

  defp current_failures(nil, _), do: []

  defp current_failures(target, cli_home) do
    if inside?(target, cli_home),
      do: [],
      else: ["#{cli_home}/current points at #{target}, outside the data home"]
  end

  defp db_warnings(%{"database_path" => db} = server, pin, cli_home) when is_binary(db) do
    home =
      case {pin, server["data_home"]} do
        {{:pinned, _var, p}, _} -> norm(p)
        {_, srv} when is_binary(srv) -> norm(srv)
        _ -> cli_home
      end

    if inside?(db, home),
      do: [],
      else: [
        "the live database #{db} is outside the data home #{home} (explicit DATABASE_PATH)"
      ]
  end

  defp db_warnings(_, _, _), do: []

  defp postgres_note(%{"database" => %{"flavour" => "postgres"}}),
    do: "; Postgres flavour, no database file to locate under the data home"

  defp postgres_note(_), do: ""

  defp inside?(path, home), do: String.starts_with?(real(path) <> "/", real(home) <> "/")

  defp norm(path), do: path |> Path.expand() |> String.trim_trailing("/")

  # `path` with every symlink resolved, component by component (the stdlib has
  # no realpath). A missing component ends the resolution there.
  defp real(path), do: resolve(Path.split(norm(path)), "/", 0)

  defp resolve(rest, acc, hops) when hops > @max_links, do: Path.join([acc | rest])
  defp resolve([], acc, _hops), do: acc
  defp resolve(["/" | rest], _acc, hops), do: resolve(rest, "/", hops)

  defp resolve([part | rest], acc, hops) do
    candidate = Path.join(acc, part)

    case File.read_link(candidate) do
      {:ok, target} -> resolve(Path.split(Path.expand(target, acc)) ++ rest, "/", hops + 1)
      {:error, _} -> resolve(rest, candidate, hops)
    end
  end

  # :none (no unit installed) | :legacy (installed, no pin) | :dev_unpinned |
  # {:pinned, variable, path}
  defp pinned_home(nil, _user_home), do: :none

  defp pinned_home(file, user_home) do
    case File.read(file) do
      {:ok, body} ->
        env = file |> drop_ins() |> Enum.reduce(pins(body), &Map.merge(&2, pins(&1)))

        case Enum.find(@pin_vars, &(Map.get(env, &1, "") != "")) do
          nil -> if dev_mode?(body), do: :dev_unpinned, else: :legacy
          var -> {:pinned, var, specifiers(Map.fetch!(env, var), user_home)}
        end

      _ ->
        :none
    end
  end

  # A source-checkout (dev) install leaves the pin out on purpose unless the
  # installing shell exported a data home, so it is not a legacy install.
  defp dev_mode?(body) do
    String.contains?(body, ".run-server.sh") or
      String.contains?(body, "[dev-mode source checkout]")
  end

  # The contents of a unit's `<unit>.d/*.conf` drop-ins, in the order systemd
  # applies them (a plist has none).
  defp drop_ins(file) do
    (file <> ".d")
    |> Path.join("*.conf")
    |> Path.wildcard()
    |> Enum.sort()
    |> Enum.flat_map(fn conf ->
      case File.read(conf) do
        {:ok, body} -> [body]
        _ -> []
      end
    end)
  end

  # The data-home variables a plist or unit body sets (later lines win).
  defp pins(body) do
    plist =
      for [_, var, value] <-
            Regex.scan(~r{<key>([A-Z_]+_DATA_HOME)</key>\s*<string>([^<]*)</string>}, body),
          var in @pin_vars,
          into: %{},
          do: {var, unescape(value)}

    # One line may carry several assignments, each bare or double-quoted.
    unit =
      for [_, line] <- Regex.scan(~r/^\s*Environment=(.*)$/m, body),
          token <- Regex.scan(~r/"([^"]*)"|(\S+)/, line, capture: :all_but_first),
          [var, value] <- [token |> Enum.join() |> String.split("=", parts: 2)],
          var in @pin_vars,
          into: %{},
          do: {var, value}

    Map.merge(plist, unit)
  end

  # systemd's `%h` (the user's home) and `%%` in a unit value.
  defp specifiers(value, user_home) do
    value
    |> String.replace("%%", <<0>>)
    |> String.replace("%h", user_home)
    |> String.replace(<<0>>, "%")
  end

  defp unescape(v),
    do:
      v
      |> String.replace("&amp;", "&")
      |> String.replace("&lt;", "<")
      |> String.replace("&gt;", ">")

  # The installed unit / plist of the generation `Supervisor.impl/0` detects
  # (`archeto.service`, or the `wardmast.service` of an un-migrated host).
  defp installed_unit_file do
    sup = ArchetoCli.Supervisor.impl()

    sup.unit_dirs()
    |> Enum.map(&Path.join(&1, sup.unit_file_name()))
    |> Enum.find(&File.regular?/1)
  end

  defp fetch_server do
    case Client.get("/api/server/platform") do
      {:ok, %{} = body} -> body
      _ -> nil
    end
  end
end
