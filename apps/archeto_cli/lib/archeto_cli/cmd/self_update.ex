defmodule ArchetoCli.Cmd.SelfUpdate do
  @moduledoc """
  `archeto self-update [--version vX.Y.Z] [--json] [--force]`
  — refresh the local `archeto` CLI escript from a **GitHub Release**.

  Downloads the `archeto` escript asset published by `.github/workflows/release.yml`,
  verifies its SHA-256 checksum, backs up the existing binary, atomically swaps
  in the new `archeto` binary, and ensures the `ato` short-alias symlink and the
  `ward` / `wm` / `arb` deprecation shims sit beside it.

  This is the production CLI-update path: the machine no longer needs a source
  checkout or a Mix/Elixir toolchain to stay current. It mirrors
  `archeto server deploy` — download a released artifact, verify, swap — so CLI
  and server self-maintain the same way.

  ## Managed installs are redirected

  It first works out how the running CLI was installed
  (`ArchetoCli.InstallKind`). Only the `~/.local/bin` install (`local_bin`) is
  updated in place. For the others it writes nothing, says what to do and
  exits `1`, so no second copy appears on `PATH`:

  | `install_kind` | Update with |
  | --- | --- |
  | `homebrew` | `brew upgrade archeto` |
  | `desktop` | the app's updater, `brew upgrade --cask archeto-desktop` or the package |
  | `server_release` | `archeto server deploy --version vX.Y.Z` |
  | `unknown` | `archeto self-update --force` |

  `--force` downloads anyway (also reinstalling the current version) and warns
  when another `archeto` exists, naming the one `PATH` runs first. `--json`
  reports `install_kind` and `suggested_command`.

  ## What it does

    1. **Resolve the target release.** Query the GitHub Releases API for
       `latest` (or the tag named by `--version`). The `owner/repo` comes from
       `ARB_RELEASE_REPO`; a `GITHUB_TOKEN`, if set, authenticates the request.
    2. **No-op if already current.** Compare the running escript's version
       against the release tag. Skips the download unless `--force` is passed.
    3. **Download the asset + checksum.** Fetch the `archeto` escript asset and its
       `archeto.sha256` sidecar from the release (falling back to `ward` /
       `ward.sha256`, then `arb` / `arb.sha256`, for a release tag that
       predates the rename).
    4. **Verify sha256.** Recompute the download's SHA-256 and compare to the
       published checksum. A mismatch aborts before anything touches disk state.
    5. **Atomic swap + links.** Back up the existing binary to `<install_path>.bak`,
       write the new binary to a temp file, `chmod +x`, then rename it over the
       existing path (rename(2) is atomic on POSIX). Alongside `archeto`, create
       the `ato` symlink (`ato -> archeto`) and the `ward` / `wm` / `arb`
       deprecation shims (a shim that is the running escript is swapped in
       last, #1433).

  ## Configuration

    * `ARB_RELEASE_REPO` — `owner/repo` to pull releases from (required).
    * `GITHUB_TOKEN` — optional; authenticates the Releases API request.
    * `WARDMAST_INSTALL_BIN` (or `ARB_INSTALL_BIN`) — install path (default `~/.local/bin/archeto`).
    * `ARB_GITHUB_API` — Releases API base (default `https://api.github.com`).

  ## Exit codes

    * `0` — the CLI was updated (or was already on the target version).
    * `1` — the CLI is updated some other way (see above), or a precondition
      failed (missing config, API/download error, checksum mismatch, write
      failure).
  """

  alias ArchetoCli.{ArgParser, BoundaryCheck, InstallKind, Output, ReleaseRepo}

  @default_github_api "https://api.github.com"
  @switches [version: :string, json: :boolean, force: :boolean]

  # The CLI is `archeto`, with `ato` as its short alias (a symlink). `ward`, `wm`
  # and `arb` are legacy shims: `ward`/`wm` print a notice and forward, `arb` forwards silently (R3,
  # docs/rename/archeto.md). The release asset keeps its legacy names for older
  # CLIs: a release publishes `archeto`, `ward` and `arb`, all the same escript.
  @cli_name "archeto"
  @short_alias "ato"
  @legacy_names ~w(ward wm arb)
  @asset_names ~w(archeto ward arb)
  # Installs a package owns: `server deploy` does not drop a second copy beside them.
  @package_kinds [:homebrew, :desktop]

  @doc "Entry point for `arb self-update` (and its `arb upgrade` alias)."
  @spec run([String.t()]) :: :ok | no_return()
  def run(argv) do
    if Output.help?(argv) do
      IO.puts(@moduledoc)
    else
      do_self_update(argv)
    end
  end

  defp do_self_update(argv) do
    # K8S-14 (bd-7n30mb): the image is the release; the CLI in a pod is never replaced.
    if Archeto.Env.pod_mode?(), do: Output.die(Archeto.Env.pod_mode_update_refusal())

    {opts, _rest, mode} = ArgParser.parse(argv, command: "archeto self-update", strict: @switches)
    force = opts[:force] || false
    install_kind = InstallKind.detect(version: opts[:version])

    # Refused before any network or disk access: nothing is written.
    if install_kind.kind != :local_bin and not force, do: refuse(mode, install_kind)

    try do
      repo = release_repo()
      release = fetch_release(repo, opts[:version])
      tag = release_tag(release)

      case install(release, repo, tag, force) do
        {:already_current, _} ->
          emit_already_current(mode, tag, install_kind)

        {:updated, prior} ->
          shadow = if force, do: shadowing(install_kind), else: %{}
          emit_updated(mode, tag, prior, install_kind, shadow)
      end

      _ = flush_pending_shim()
      :ok
    catch
      {:self_update_failed, msg, nil} -> Output.die(msg)
      {:self_update_failed, msg, hint} -> Output.die(msg, hint)
    end
  end

  @doc """
  Install the `arb` escript from an already-fetched release (`repo`/`tag`) —
  the half of `arb self-update` that `arb server deploy` runs after a green
  deploy so the CLI matches the server it just put live.

  Never halts the VM: a failure comes back as `{:error, message}` because the
  caller's own work (a healthy server deploy) is already done. Quiet on stdout
  so a `--json` deploy stays one object.

  A CLI a package owns (Homebrew, the desktop app) is left alone: the result is
  `updated: false` with `:skipped` saying how to update it.
  """
  @spec install_from_release(String.t(), map(), String.t()) ::
          {:ok, %{updated: boolean(), version: String.t(), previous_version: String.t() | nil}}
          | {:error, String.t()}
  def install_from_release(repo, release, tag) do
    case InstallKind.detect(version: tag) do
      %{kind: kind} = install_kind when kind in @package_kinds ->
        {:ok,
         %{
           updated: false,
           version: tag,
           previous_version: nil,
           install_kind: Atom.to_string(kind),
           suggested_command: install_kind.command,
           skipped: install_kind.message
         }}

      _ ->
        replace_from_release(repo, release, tag)
    end
  end

  defp replace_from_release(repo, release, tag) do
    Process.put(:arb_self_update_quiet, true)

    try do
      case install(release, repo, tag, true) do
        {:updated, prior} ->
          {:ok,
           %{updated: true, version: tag, previous_version: prior, install_path: install_path()}}

        {:already_current, _} ->
          {:ok, %{updated: false, version: tag, previous_version: nil}}
      end
    catch
      {:self_update_failed, msg, _hint} -> {:error, msg}
    after
      Process.delete(:arb_self_update_quiet)
    end
  end

  defp install(release, repo, tag, force) do
    # Strip the leading `v` from the tag before comparing with the app version
    # (the app version is stored without the prefix, e.g. "0.1.10").
    tag_version = String.trim_leading(tag, "v")
    current_version = ArchetoCli.Version.app_version()

    if not force and tag_version == current_version do
      {:already_current, current_version}
    else
      {cli_url, sha_url} = cli_assets(release, tag)

      log("Downloading archeto escript from #{repo}@#{tag}…")
      cli_bytes = download_binary(cli_url)
      expected_sha = parse_sha256(download_binary(sha_url))

      verify_sha256!(cli_bytes, expected_sha)
      log("Checksum verified (sha256 #{String.slice(expected_sha, 0, 12)}…).")

      atomic_swap!(install_path(), cli_bytes)
      {:updated, current_version}
    end
  end

  # Every failure inside the install path throws, so `arb self-update` can turn
  # it into a halt and `install_from_release/3` into an `{:error, _}`.
  @spec fail(String.t()) :: no_return()
  @spec fail(String.t(), String.t() | nil) :: no_return()
  defp fail(msg, hint \\ nil), do: throw({:self_update_failed, msg, hint})

  # ---- install kind --------------------------------------------------------

  @spec refuse(:text | :json, InstallKind.t()) :: no_return()
  defp refuse(:json, install_kind) do
    Output.emit_json(
      Map.merge(kind_fields(install_kind), %{
        ok: false,
        updated: false,
        path: install_kind.path,
        error: install_kind.message
      })
    )

    Output.halt(1)
  end

  defp refuse(:text, install_kind) do
    Output.die(
      install_kind.message,
      "Nothing was written. `--force` downloads to #{install_path()} anyway."
    )
  end

  defp kind_fields(install_kind),
    do: %{install_kind: install_kind.kind, suggested_command: install_kind.command}

  # After a forced install: warn about the other copies of `archeto` and name
  # the one the shell now runs. `%{}` when the installed copy is the only one.
  defp shadowing(install_kind) do
    installed = install_path()
    installed_file = InstallKind.canonical(installed)
    copies = InstallKind.path_copies(install_path: installed)

    others =
      Enum.reject(copies, &(&1.resolved == installed_file)) ++
        running_copy(install_kind, copies, installed_file)

    if others == [] do
      %{}
    else
      runs_first = Enum.at(copies, 0, %{})[:path]
      warning = shadow_warning(others, runs_first, Path.dirname(installed), copies)
      IO.puts(:stderr, "warning: " <> warning)
      %{runs_first: runs_first, warning: warning}
    end
  end

  # The copy this run started from, when `PATH` does not list it (an app bundle).
  # A `~/.local/bin` run started from a file the install has just replaced.
  defp running_copy(%{kind: :local_bin}, _copies, _installed_file), do: []
  defp running_copy(%{path: nil}, _copies, _installed_file), do: []

  defp running_copy(%{path: path, kind: kind}, copies, installed_file) do
    listed? = path == installed_file or Enum.any?(copies, &(&1.resolved == path))

    if listed? or not File.regular?(path),
      do: [],
      else: [%{path: path, resolved: path, kind: kind}]
  end

  defp shadow_warning(others, runs_first, install_dir, copies) do
    target = InstallKind.realpath(install_dir)
    on_path? = Enum.any?(copies, &(InstallKind.realpath(Path.dirname(&1.path)) == target))

    first =
      if runs_first,
        do: " `archeto` now runs #{runs_first}, the first on PATH.",
        else: " No `archeto` is on PATH."

    missing = if on_path?, do: "", else: " #{install_dir} is not on PATH."

    "another copy of archeto exists: " <>
      Enum.map_join(others, ", ", &InstallKind.label/1) <> "." <> first <> missing
  end

  # ---- release resolution --------------------------------------------------

  defp release_repo do
    case ReleaseRepo.resolve() do
      {:ok, repo, source} ->
        IO.puts(:stderr, "Release source: #{repo} (#{ReleaseRepo.describe(source)}).")
        repo

      :error ->
        fail(
          "could not determine which GitHub repo publishes Archeto releases",
          "Set ARB_RELEASE_REPO=owner/repo, or use a release-built archeto (it carries its own repo)."
        )
    end
  end

  defp fetch_release(repo, nil), do: github_get!(repo, "releases/latest", "latest")
  defp fetch_release(repo, tag), do: github_get!(repo, "releases/tags/#{tag}", tag)

  defp github_get!(repo, path, what) do
    url = github_api() <> "/repos/" <> repo <> "/" <> path

    case BoundaryCheck.check_url(url) do
      :ok -> :ok
      {:error, msg} -> fail(msg)
    end

    req_opts =
      [
        method: :get,
        url: url,
        headers: github_headers(),
        receive_timeout: 30_000,
        retry: false
      ] ++ test_opts()

    case Req.request(req_opts) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        body

      {:ok, %Req.Response{status: 404}} ->
        fail(
          "no #{what} release found in #{repo}",
          "Check `--version` matches a published tag, or publish a release first."
        )

      {:ok, %Req.Response{status: status}} ->
        fail("GitHub Releases API returned HTTP #{status} for #{url}")

      {:error, reason} ->
        fail(
          "could not reach the GitHub Releases API",
          "Requesting #{url} failed: #{inspect(reason)}"
        )
    end
  end

  defp release_tag(%{"tag_name" => tag}) when is_binary(tag) and tag != "", do: tag

  defp release_tag(_),
    do: fail("release metadata has no tag_name", "The Releases API response was malformed.")

  # Locate the `archeto` escript asset and its `archeto.sha256` sidecar, falling
  # back to `ward` and then `arb` (release tags that predate the rename).
  defp cli_assets(%{"assets" => assets}, tag) when is_list(assets) do
    found =
      Enum.find_value(@asset_names, fn name ->
        with url when is_binary(url) <- asset_url(assets, name), do: {name, url}
      end)

    case found do
      {name, url} ->
        require_sha_url(assets, url, name <> ".sha256", tag)

      nil ->
        fail(
          "release #{tag} has no asset named `#{@cli_name}`",
          "The release workflow should publish it; re-run the build if it's missing."
        )
    end
  end

  defp cli_assets(_, tag), do: fail("release #{tag} has no assets")

  defp require_sha_url(assets, bin_url, sha_name, tag) do
    case asset_url(assets, sha_name) do
      sha_url when is_binary(sha_url) ->
        {bin_url, sha_url}

      nil ->
        fail(
          "release #{tag} has no checksum asset named `#{sha_name}`",
          "Refusing to update without a checksum to verify the download against."
        )
    end
  end

  defp asset_url(assets, name) do
    Enum.find_value(assets, fn
      %{"name" => ^name, "browser_download_url" => url} when is_binary(url) -> url
      _ -> nil
    end)
  end

  # ---- download + verify ---------------------------------------------------

  defp download_binary(url) do
    case BoundaryCheck.check_url(url) do
      :ok -> :ok
      {:error, msg} -> fail(msg)
    end

    req_opts =
      [
        method: :get,
        url: url,
        headers: github_headers(),
        decode_body: false,
        raw: true,
        receive_timeout: 120_000,
        retry: false
      ] ++ test_opts()

    case Req.request(req_opts) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        body

      {:ok, %Req.Response{status: status}} ->
        fail("download failed: HTTP #{status} for #{url}")

      {:error, reason} ->
        fail("download failed for #{url}", inspect(reason))
    end
  end

  defp parse_sha256(contents) do
    contents
    |> to_string()
    |> String.trim_leading()
    |> String.split(~r/\s+/, parts: 2)
    |> List.first()
    |> case do
      hex when is_binary(hex) and hex != "" -> String.downcase(hex)
      _ -> fail("could not parse the published sha256 checksum")
    end
  end

  defp verify_sha256!(bytes, expected) do
    actual = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

    unless actual == expected do
      fail(
        "sha256 checksum mismatch — refusing to update",
        "expected #{expected}\n             got #{actual}\n" <>
          "The download is corrupt or tampered with. Aborting before touching the binary."
      )
    end
  end

  # ---- atomic swap ---------------------------------------------------------

  defp atomic_swap!(install_path, bytes) do
    install_dir = Path.dirname(install_path)

    case File.mkdir_p(install_dir) do
      :ok -> :ok
      {:error, reason} -> fail("could not create #{install_dir}: #{inspect(reason)}")
    end

    backup_existing!(install_path, install_dir)

    # Write to a temp file alongside the target, then rename(2) over it.
    tmp = install_path <> ".new"
    _ = File.rm(tmp)

    with :ok <- File.write(tmp, bytes),
         :ok <- File.chmod(tmp, 0o755),
         :ok <- File.rename(tmp, install_path),
         :ok <- install_links(install_path) do
      :ok
    else
      {:error, reason} ->
        _ = File.rm(tmp)
        fail("failed to install archeto to #{install_path}", inspect(reason))
    end
  end

  defp backup_existing!(install_path, install_dir) do
    # Back up the existing binary so the user can roll back manually. Crossing
    # the rename on a host that only has a legacy-named escript so far (`ward`,
    # then `arb`), back that one up before its shim replaces it.
    source = if File.exists?(install_path), do: install_path, else: legacy_escript(install_dir)

    if source do
      bak = install_path <> ".bak"

      case File.copy(source, bak) do
        {:ok, _} -> log("Backed up existing binary to #{bak}")
        {:error, reason} -> fail("could not back up #{source}: #{inspect(reason)}")
      end
    end
  end

  defp legacy_escript(install_dir) do
    Enum.find_value(~w(ward arb), fn name ->
      path = Path.join(install_dir, name)
      if File.regular?(path), do: path
    end)
  end

  @doc """
  Create the `ato` short-alias symlink (`ato -> <target>`) and the `ward`,
  `wm` and `arb` deprecation shims alongside `install_path`.

  A shim whose path is the running escript is staged as `<name>.new` and
  renamed in by `flush_pending_shim/0` (see there).
  """
  @spec install_links(String.t()) :: :ok | {:error, term()}
  def install_links(install_path) do
    install_dir = Path.dirname(install_path)
    target_name = Path.basename(install_path)
    alias_path = Path.join(install_dir, @short_alias)
    alias_tmp = alias_path <> ".new"

    Process.delete(:arb_pending_shims)
    _ = File.rm(alias_tmp)

    with :ok <- File.ln_s(target_name, alias_tmp),
         :ok <- File.rename(alias_tmp, alias_path),
         :ok <- install_shims(install_dir, target_name) do
      :ok
    else
      {:error, reason} ->
        _ = File.rm(alias_tmp)
        {:error, reason}
    end
  end

  defp install_shims(install_dir, target_name) do
    Enum.reduce_while(@legacy_names, :ok, fn name, :ok ->
      path = Path.join(install_dir, name)
      tmp = path <> ".new"
      _ = File.rm(tmp)

      with :ok <- File.write(tmp, shim(name, target_name)),
           :ok <- File.chmod(tmp, 0o755),
           :ok <- place_shim(tmp, path) do
        {:cont, :ok}
      else
        {:error, _} = err ->
          _ = File.rm(tmp)
          {:halt, err}
      end
    end)
  end

  # An escript lazily loads modules from its own file, so renaming a shim over
  # the file that is currently running makes the next module load read shell
  # text and abort the VM. When the target is the running script (an old `ward`,
  # `wm` or `arb` escript running `self-update`), leave the staged `.new` file
  # and record it; `flush_pending_shim/0` renames it in once the caller has
  # finished (report printed, status written).
  defp place_shim(tmp, path) do
    if running_script?(path) do
      Process.put(:arb_pending_shims, [{tmp, path} | Process.get(:arb_pending_shims, [])])
      :ok
    else
      File.rename(tmp, path)
    end
  end

  defp running_script?(path) do
    running =
      Process.get(:arb_running_script_override) ||
        try do
          to_string(:escript.script_name())
        catch
          _, _ -> nil
        end

    is_binary(running) and same_file?(Path.expand(running), Path.expand(path))
  end

  # Same path, or the same inode on the same device (follows every symlink,
  # including symlinked directories).
  defp same_file?(a, b) do
    a == b or
      case {File.stat(a), File.stat(b)} do
        {{:ok, %{inode: i, major_device: d, minor_device: m}},
         {:ok, %{inode: i, major_device: d, minor_device: m}}}
        when i != 0 ->
          true

        _ ->
          false
      end
  end

  @doc """
  Rename the deferred shims into place (see `install_links/1`). Call it as the
  last thing a command does, after its output is written. No-op when nothing
  was deferred.
  """
  @spec flush_pending_shim() :: :ok | {:error, term()}
  def flush_pending_shim do
    Process.delete(:arb_pending_shims)
    |> List.wrap()
    |> Enum.reverse()
    |> Enum.reduce(:ok, fn {tmp, dest}, acc ->
      case File.rename(tmp, dest) do
        :ok ->
          acc

        {:error, _} = err ->
          _ = File.rm(tmp)
          err
      end
    end)
  end

  @doc """
  A shim for a legacy command name (`ward`, `wm`, `arb`): `exec`s the `archeto`
  CLI with the caller's `argv` and its exit code. `ward` and `wm` print a
  one-line deprecation notice to stderr first; `arb` is the frozen
  worker-contract binary, so its shim forwards silently and worker output is
  unchanged.
  """
  @spec shim(String.t(), String.t()) :: String.t()
  def shim(name, target_name \\ @cli_name) do
    notice =
      if name == "arb",
        do: "",
        else: "echo '" <> deprecation_notice(name) <> "' >&2\n"

    """
    #!/bin/sh
    #{notice}dir=$(CDPATH= cd -- "$(dirname -- "$0")" 2>/dev/null && pwd)
    if [ -n "$dir" ] && [ -x "$dir/#{target_name}" ]; then
      exec "$dir/#{target_name}" "$@"
    fi
    exec #{target_name} "$@"
    """
  end

  @doc "The one-line deprecation notice a shim (or an old escript run under a legacy name) prints."
  @spec deprecation_notice(String.t()) :: String.t()
  def deprecation_notice(name),
    do:
      "#{name}: note: `#{name}` is deprecated; use `#{@cli_name}` (or `#{@short_alias}`) instead."

  @doc """
  The notice for a legacy name when `archeto` could not be put in place: it
  says how to install it rather than pointing at a missing command.
  """
  @spec missing_cli_notice(String.t()) :: String.t()
  def missing_cli_notice(name),
    do:
      "#{name}: note: `#{name}` is deprecated, and `#{@cli_name}` is not installed; " <>
        "run `#{name} install cli` (or download the `#{@cli_name}` release asset) to install " <>
        "`#{@cli_name}` and `#{@short_alias}`."

  @doc """
  First run of a new CLI under a legacy name (`ward`/`wm`), as left behind by a
  pre-R3 CLI whose `server deploy`/`self-update` only knew the `ward` asset:
  install `archeto`, `ato` and the shims beside it when `archeto` is missing.

  Returns `:present` (nothing to do), `:not_legacy`, `{:installed, path}` or
  `{:error, reason}`. The running file is only replaced by `flush_pending_shim/0`.
  """
  @spec bootstrap_from_legacy(String.t() | nil) ::
          :present | :not_legacy | {:installed, String.t()} | {:error, term()}
  def bootstrap_from_legacy(script) when is_binary(script) and script != "" do
    install_dir = script |> Path.expand() |> Path.dirname()
    target = Path.join(install_dir, @cli_name)

    cond do
      Path.basename(script) not in ["ward", "wm"] -> :not_legacy
      File.exists?(target) -> :present
      System.find_executable(@cli_name) != nil -> :present
      true -> install_beside(script, target)
    end
  end

  def bootstrap_from_legacy(_), do: :not_legacy

  defp install_beside(script, target) do
    tmp = target <> ".new"

    with {:ok, bytes} <- File.read(script),
         :ok <- File.write(tmp, bytes),
         :ok <- File.chmod(tmp, 0o755),
         :ok <- File.rename(tmp, target),
         :ok <- install_links(target) do
      {:installed, target}
    else
      {:error, _} = err ->
        _ = File.rm(tmp)
        err
    end
  end

  @doc "The legacy command names that are deprecation shims (`ward`, `wm`, `arb`)."
  @spec legacy_names() :: [String.t()]
  def legacy_names, do: @legacy_names

  # ---- paths / config ------------------------------------------------------

  @doc "Where the `archeto` escript is installed (`WARDMAST_INSTALL_BIN` / `ARB_INSTALL_BIN`, default `~/.local/bin/archeto`)."
  @spec install_path() :: String.t()
  def install_path do
    case Archeto.Env.get("WARDMAST_INSTALL_BIN") do
      path when is_binary(path) and path != "" ->
        normalize_install_path(Path.expand(path))

      _ ->
        Path.join(System.user_home!(), ".local/bin/archeto")
    end
  end

  # An install path that names a legacy command or the alias installs the CLI
  # itself under its own name; the others are links beside it.
  defp normalize_install_path(path) do
    if Path.basename(path) in [@short_alias | @legacy_names] do
      Path.join(Path.dirname(path), @cli_name)
    else
      path
    end
  end

  defp github_api, do: BoundaryCheck.github_api(@default_github_api)

  defp github_headers do
    base = [
      {"accept", "application/vnd.github+json"},
      {"x-github-api-version", "2022-11-28"}
    ]

    case System.get_env("GITHUB_TOKEN") do
      token when is_binary(token) and token != "" ->
        [{"authorization", "Bearer #{token}"} | base]

      _ ->
        base
    end
  end

  defp test_opts, do: Process.get(:bd2_req_options, [])

  defp log(msg) do
    cond do
      Process.get(:bd2_req_options) -> :ok
      Process.get(:arb_self_update_quiet) -> IO.puts(:stderr, msg)
      true -> IO.puts(msg)
    end
  end

  # ---- output --------------------------------------------------------------

  defp emit_already_current(:json, tag, install_kind) do
    Output.emit_json(
      Map.merge(kind_fields(install_kind), %{
        version: tag,
        updated: false,
        already_current: true,
        ok: true
      })
    )
  end

  defp emit_already_current(:text, tag, _install_kind) do
    IO.puts("Already on #{tag} — nothing to update.")
    IO.puts("(Pass --force to reinstall the same version, or --version to pick another.)")
  end

  defp emit_updated(:json, tag, prior_version, install_kind, shadow) do
    install_kind
    |> kind_fields()
    |> Map.merge(shadow)
    |> Map.merge(%{
      version: tag,
      previous_version: prior_version,
      updated: true,
      already_current: false,
      install_path: install_path(),
      ok: true
    })
    |> Output.emit_json()
  end

  defp emit_updated(:text, tag, prior_version, _install_kind, _shadow) do
    install = install_path()
    IO.puts("")

    IO.puts(
      "Updated archeto to #{tag}" <> if(prior_version, do: " (was #{prior_version})", else: "")
    )

    IO.puts("Installed at #{install}")
    IO.puts("")
    IO.puts("Run `archeto version` to confirm the new version is active.")
  end
end
