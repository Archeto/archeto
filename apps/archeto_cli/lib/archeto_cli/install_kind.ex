defmodule ArchetoCli.InstallKind do
  @moduledoc """
  How the running `archeto` CLI was installed, and which command updates it.

  The CLI-side counterpart of `Archeto.Release.InstallKind` (which classifies
  the server). `self-update`, `version` and `doctor` all ask here, so they agree.

  The running script is resolved through every symlink, then matched in order:

  | Kind | Resolved path | Updated by |
  | --- | --- | --- |
  | `homebrew` | `…/Cellar/archeto/<ver>/…` (or under `HOMEBREW_CELLAR`) | `brew upgrade archeto` |
  | `desktop` | inside `Archeto.app`, or the Linux package's `lib/Archeto/release` | the app's updater, the cask or the package |
  | `server_release` | a release under the data home, or a release bundle | `archeto server deploy` |
  | `local_bin` | the install path (`~/.local/bin/archeto`) or a legacy name beside it | `archeto self-update` |
  | `unknown` | anything else | `archeto self-update --force` |

  A release under the data home counts as `desktop` while the desktop shell that
  supervises that data home is running.
  """

  alias ArchetoCli.Cmd.ReleaseDeploy.AppUpdate.InstallGuard
  alias ArchetoCli.Cmd.SelfUpdate

  @cli_name "archeto"
  @install_names ~w(archeto ato ward wm arb)
  @formulae ~w(archeto ward wardmast arbiter)
  # Both product names: an install from before the rename keeps the old one.
  @package_dirs Enum.map(Archeto.Footprint.generations(), &Archeto.Footprint.title/1)
  @app_bundles Enum.map(@package_dirs, &(&1 <> ".app"))
  @launchers ~w(archeto-cli ward)
  @release_escript "archeto.escript"
  @max_link_hops 40

  @enforce_keys [:kind, :path, :command, :message]
  defstruct [:kind, :path, :command, :message]

  @type kind :: :homebrew | :desktop | :server_release | :local_bin | :unknown
  @type t :: %__MODULE__{
          kind: kind(),
          path: String.t() | nil,
          command: String.t() | nil,
          message: String.t()
        }
  @type path_copy :: %{path: String.t(), resolved: String.t(), kind: kind()}

  @doc """
  Classify the running CLI.

  Options: `:script` (default: the running escript), `:install_path` (default:
  `ArchetoCli.Cmd.SelfUpdate.install_path/0`), `:version` (the release tag to
  name in the suggested command).
  """
  @spec detect(keyword()) :: t()
  def detect(opts \\ []) do
    script = Keyword.get_lazy(opts, :script, &running_script/0)
    install_path = Keyword.get_lazy(opts, :install_path, &SelfUpdate.install_path/0)
    resolved = script && canonical(script)
    kind = if script, do: classify(script, resolved, install_path), else: :unknown

    describe(kind, resolved, install_path, opts[:version])
  end

  @doc """
  Every distinct `archeto` on `PATH`, first (the one the shell runs) first.
  Entries that resolve to the same file are listed once.

  Options: `:path_env` (default: `PATH`), `:install_path`.
  """
  @spec path_copies(keyword()) :: [path_copy()]
  def path_copies(opts \\ []) do
    path_env = Keyword.get_lazy(opts, :path_env, &path_env/0)
    install_path = Keyword.get_lazy(opts, :install_path, &SelfUpdate.install_path/0)

    path_env
    |> String.split(":", trim: true)
    |> Enum.map(&Path.join(Path.expand(&1), @cli_name))
    |> Enum.filter(&executable?/1)
    |> Enum.map(fn path ->
      resolved = canonical(path)
      %{path: path, resolved: resolved, kind: classify(path, resolved, install_path)}
    end)
    |> Enum.uniq_by(& &1.resolved)
  end

  @doc "A warning when more than one `archeto` is on `PATH`, else nil."
  @spec shadowing_warning([path_copy()]) :: String.t() | nil
  def shadowing_warning([first, _ | _] = copies) do
    "#{length(copies)} copies of `archeto` are on PATH: " <>
      Enum.map_join(copies, ", ", &label/1) <>
      ". `archeto` runs #{label(first)}; the others are shadowed."
  end

  def shadowing_warning(_), do: nil

  @doc "`<path> (<install kind>)`."
  @spec label(path_copy()) :: String.t()
  def label(%{path: path, kind: kind}), do: "#{path} (#{kind})"

  @doc "`path` with every symlink in it followed. Missing components are kept as written."
  @spec realpath(String.t()) :: String.t()
  def realpath(path), do: resolve(path |> Path.expand() |> Path.split(), "/", @max_link_hops)

  @doc "`realpath/1`, with a release launcher mapped to the escript it runs."
  @spec canonical(String.t()) :: String.t()
  def canonical(path) do
    resolved = realpath(path)
    escript = Path.join(Path.dirname(resolved), @release_escript)

    if Path.basename(resolved) in @launchers and File.regular?(escript),
      do: escript,
      else: resolved
  end

  # The running script, or nil when this is not an escript.
  defp running_script do
    case Process.get(:arb_running_script_override) do
      nil ->
        script = to_string(:escript.script_name())
        if File.regular?(script), do: script

      override ->
        override
    end
  catch
    _, _ -> nil
  end

  defp path_env, do: Process.get(:arb_path_override) || System.get_env("PATH") || ""

  defp executable?(path) do
    match?(
      {:ok, %File.Stat{type: :regular, mode: mode}} when Bitwise.band(mode, 0o111) != 0,
      File.stat(path)
    )
  end

  defp resolve([], acc, _hops), do: acc

  defp resolve([segment | rest], acc, hops) do
    next = Path.join(acc, segment)

    case :file.read_link_all(next) do
      {:ok, target} when hops > 0 ->
        target = Path.expand(to_string(target), acc)
        resolve(Path.split(target) ++ rest, "/", hops - 1)

      _ ->
        resolve(rest, next, hops)
    end
  end

  # ---- classification ------------------------------------------------------

  defp classify(path, resolved, install_path) do
    segments = Path.split(resolved)

    cond do
      homebrew?(segments, resolved) -> :homebrew
      app_bundle?(segments) or linux_package?(segments) -> :desktop
      data_home_release?(resolved) -> data_home_kind()
      release_bundle?(resolved) -> :server_release
      local_install?(path, resolved, install_path) -> :local_bin
      true -> :unknown
    end
  end

  defp homebrew?(segments, resolved) do
    cellar = System.get_env("HOMEBREW_CELLAR")

    under_cellar? =
      is_binary(cellar) and cellar != "" and
        Enum.any?(@formulae, &under?(resolved, Path.join(realpath(cellar), &1)))

    under_cellar? or
      segments
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.any?(fn [dir, formula] -> dir == "Cellar" and formula in @formulae end)
  end

  defp app_bundle?(segments), do: Enum.any?(segments, &(&1 in @app_bundles))

  defp linux_package?(segments) do
    segments
    |> Enum.chunk_every(3, 1, :discard)
    |> Enum.any?(fn [lib, app, release] ->
      lib == "lib" and app in @package_dirs and release == "release"
    end)
  end

  defp data_home_release?(resolved) do
    home = realpath(Archeto.Env.data_home())
    current = realpath(Path.join(home, "current"))

    under?(resolved, Path.join(home, "releases")) or under?(resolved, current)
  end

  defp data_home_kind do
    if InstallGuard.shell_running?(), do: :desktop, else: :server_release
  end

  defp release_bundle?(resolved) do
    Path.basename(resolved) == @release_escript and
      Enum.any?(@launchers, &File.regular?(Path.join(Path.dirname(resolved), &1)))
  end

  # Either the path as invoked or its target sits at the install location.
  defp local_install?(path, resolved, install_path) do
    install_dir = realpath(Path.dirname(install_path))
    names = [Path.basename(install_path) | @install_names]

    Enum.any?([Path.expand(path), resolved], fn candidate ->
      Path.basename(candidate) in names and realpath(Path.dirname(candidate)) == install_dir
    end)
  end

  defp under?(path, dir), do: String.starts_with?(path, dir <> "/")

  # ---- what to tell the user -----------------------------------------------

  defp describe(:homebrew, path, _install_path, _version) do
    new(
      :homebrew,
      path,
      "brew upgrade archeto",
      "archeto was installed with Homebrew; run `brew upgrade archeto`"
    )
  end

  defp describe(:desktop, path, _install_path, version) do
    {command, how} = desktop_update(path, version)

    new(
      :desktop,
      path,
      command,
      "this archeto belongs to the Archeto desktop app; use the app's updater" <> how
    )
  end

  defp describe(:server_release, path, _install_path, version) do
    command = "archeto server deploy" <> if(version, do: " --version #{version}", else: "")
    pin = if version, do: "", else: " (add `--version vX.Y.Z` to pin a release)"

    new(
      :server_release,
      path,
      command,
      "this archeto belongs to a server release (#{path}); update it with `#{command}`#{pin}"
    )
  end

  defp describe(:local_bin, path, _install_path, _version) do
    new(
      :local_bin,
      path,
      "archeto self-update",
      "archeto is installed at #{path}; `archeto self-update` updates it"
    )
  end

  defp describe(:unknown, path, install_path, _version) do
    new(
      :unknown,
      path,
      "archeto self-update --force",
      "could not tell how this archeto was installed (running from #{path || "an unknown path"}); " <>
        "`archeto self-update --force` downloads it to #{install_path}"
    )
  end

  defp new(kind, path, command, message),
    do: %__MODULE__{kind: kind, path: path, command: command, message: message}

  # The command for the desktop app's own package, and how to say it.
  defp desktop_update(path, version) do
    cond do
      app_bundle?(Path.split(path)) or InstallGuard.install_kind() == "macos-app" ->
        command = "brew upgrade --cask archeto-desktop"
        {command, ", or run `#{command}`"}

      InstallGuard.install_kind() == "deb" ->
        package_update("sudo apt install", "deb", version)

      InstallGuard.install_kind() == "rpm" ->
        package_update("sudo dnf install", "rpm", version)

      true ->
        {nil, ", or install the new package from the release page"}
    end
  end

  defp package_update(installer, extension, version) do
    command = "#{installer} ./Archeto-#{version || "<version>"}-linux-x86_64.#{extension}"
    {command, ", or download the new package from the release page and run `#{command}`"}
  end
end
