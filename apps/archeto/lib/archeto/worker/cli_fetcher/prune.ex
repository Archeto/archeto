defmodule Archeto.Worker.CliFetcher.Prune do
  @moduledoc """
  Removes what `Archeto.Worker.CliFetcher.Cache` no longer needs. Without it the
  cache keeps every version the daily bump ever fetched (#2024: 18 GB in two
  months).

  Per CLI and platform it keeps:

    * the pinned version (`CliFetcher.pin/2`) and the `:keep_previous` (2)
      versions below it, for rollback; with no pin, or a pinned version not
      cached yet, the newest three as well;
    * every version a CLI set in use names: the set of a live run, the set held
      by `worker.cli_set.hold`, and any set materialized in the last 24 hours
      (every spawn and image build rewrites its set's `manifest.json`). A live
      run's `harness_version` is kept too;
    * a manifest written within `:grace_seconds` (an hour).

  Manifests are removed first and objects second, so an interrupted prune leaves
  unreferenced objects, never a broken entry. An object goes only when no
  remaining manifest references it and it is older than the grace period; if any
  remaining manifest cannot be read, no object goes. `*.tmp*` files older than
  the grace period are swept.

  Never touches the network: a removed version that is wanted again is fetched
  and verified by the fetcher like any other.

  Options: `:root` (the cache, `Cache.root/1`), `:sets_root` (the materialized
  CLI sets, `<image root>/cli-sets`), `:keep_previous`, `:grace_seconds`,
  `:only` (CLI names whose versions may be removed; default all),
  `CliFetcher.pin/2`'s `:pins` and `:arb_version`, and `:live_runs`
  (`fn -> {:ok, runs} | {:error, reason} end`, a test seam).
  `config :archeto, :cli_prune_opts` supplies defaults.
  """

  alias Archeto.Config.Paths
  alias Archeto.Settings
  alias Archeto.Worker.CliFetcher
  alias Archeto.Worker.CliFetcher.Cache
  alias Archeto.Worker.CliFetcher.Semver
  alias Archeto.Worker.CliSet
  alias Archeto.Workers.Run

  require Ash.Query
  require Logger

  @keep_previous 2
  @grace_seconds 3600
  @in_use_seconds 86_400

  @manifest_name ~r/\A(\d+\.\d+\.\d+)-([a-z0-9]+-[a-z0-9_]+)\.json\z/
  @object_name ~r/\A[0-9a-f]{64}\z/

  @type report :: %{
          versions: [%{name: String.t(), version: String.t(), platform: String.t()}],
          objects: non_neg_integer(),
          temp_files: non_neg_integer(),
          freed_bytes: non_neg_integer(),
          objects_skipped: String.t() | nil
        }

  @doc """
  Prune the cache. `{:error, {:in_use_unknown, reason}}` removes nothing: what
  live runs use could not be read.
  """
  @spec run(keyword()) :: {:ok, report()} | {:error, {:in_use_unknown, term()}}
  def run(opts \\ []) do
    opts = Keyword.merge(Application.get_env(:archeto, :cli_prune_opts, []), opts)
    root = Cache.root(opts)

    Cache.locked(root, fn ->
      case in_use(opts) do
        {:ok, in_use} -> {:ok, prune(root, in_use, opts)}
        {:error, reason} -> {:error, {:in_use_unknown, reason}}
      end
    end)
  end

  defp prune(root, in_use, opts) do
    cutoff = System.os_time(:second) - Keyword.get(opts, :grace_seconds, @grace_seconds)

    %{versions: [], objects: 0, temp_files: 0, freed_bytes: 0, objects_skipped: nil}
    |> remove_entries(root, in_use, cutoff, opts)
    |> remove_objects(root, cutoff)
    |> remove_temps(root, cutoff)
    |> log()
  end

  # ---- manifests ---------------------------------------------------------

  defp remove_entries(report, root, in_use, cutoff, opts) do
    only = Keyword.get_lazy(opts, :only, &CliFetcher.names/0)

    for name <- CliFetcher.names(),
        name in only,
        {platform, versions} <- cached_versions(root, name),
        version <- removable(name, versions, opts),
        {name, version} not in in_use,
        path = Path.join([root, "entries", name, "#{version}-#{platform}.json"]),
        reduce: report do
      report ->
        case remove_old(path, cutoff) do
          {:ok, size} ->
            entry = %{name: name, version: version, platform: platform}
            %{add_freed(report, size) | versions: report.versions ++ [entry]}

          :kept ->
            report
        end
    end
  end

  # `%{platform => versions, newest first}`.
  defp cached_versions(root, name) do
    Path.join([root, "entries", name])
    |> ls()
    |> Enum.flat_map(&parse_manifest_name/1)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {platform, versions} ->
      {platform, Enum.sort(versions, &(not Semver.newer?(&2, &1)))}
    end)
  end

  defp parse_manifest_name(file) do
    with [version, platform] <- Regex.run(@manifest_name, file, capture: :all_but_first),
         true <- Semver.stable?(version) do
      [{platform, version}]
    else
      _ -> []
    end
  end

  # The versions rollback does not need. `versions` is newest first.
  defp removable(name, versions, opts) do
    pin = CliFetcher.pin(name, opts)
    keep = Keyword.get(opts, :keep_previous, @keep_previous)

    previous =
      if Semver.stable?(pin),
        do: versions |> Enum.filter(&Semver.newer?(pin, &1)) |> Enum.take(keep),
        else: []

    # With no pin, or a pinned version this cache does not hold yet, what is
    # cached is all there is to fall back to.
    newest = if pin in versions, do: [], else: Enum.take(versions, keep + 1)

    Enum.reject(versions, &(&1 == pin or &1 in previous or &1 in newest))
  end

  # ---- objects and temp files --------------------------------------------

  defp remove_objects(report, root, cutoff) do
    case references(root) do
      {:ok, refs} ->
        for path <- files_two_deep(Path.join(root, "objects")),
            sha = Path.basename(path),
            Regex.match?(@object_name, sha),
            not MapSet.member?(refs, sha),
            reduce: report do
          report ->
            case remove_old(path, cutoff) do
              {:ok, size} -> %{add_freed(report, size) | objects: report.objects + 1}
              :kept -> report
            end
        end

      {:error, reason} ->
        %{report | objects_skipped: reason}
    end
  end

  # The sha256 of every file a manifest still on disk names. A manifest that does
  # not parse is already a cache miss; one that cannot be read may not be.
  defp references(root) do
    entries = Path.join(root, "entries")

    with {:ok, names} <- list(entries) do
      Enum.reduce_while(names, {:ok, MapSet.new()}, fn name, {:ok, refs} ->
        case dir_references(Path.join(entries, name), refs) do
          {:ok, refs} -> {:cont, {:ok, refs}}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  defp dir_references(dir, refs) do
    with {:ok, files} <- list(dir) do
      files
      |> Enum.filter(&String.ends_with?(&1, ".json"))
      |> Enum.reduce_while({:ok, refs}, fn file, {:ok, refs} ->
        path = Path.join(dir, file)

        case File.read(path) do
          {:ok, text} -> {:cont, {:ok, MapSet.union(refs, manifest_shas(text))}}
          {:error, reason} -> {:halt, {:error, "cannot read #{path}: #{reason}"}}
        end
      end)
    end
  end

  defp manifest_shas(text) do
    case Jason.decode(text) do
      {:ok, %{"files" => files}} when is_list(files) ->
        for %{"sha256" => sha} <- files, into: MapSet.new(), do: sha

      _ ->
        MapSet.new()
    end
  end

  defp list(dir) do
    case File.ls(dir) do
      {:ok, names} -> {:ok, names}
      {:error, reason} when reason in [:enoent, :enotdir] -> {:ok, []}
      {:error, reason} -> {:error, "cannot list #{dir}: #{reason}"}
    end
  end

  # A store that fails removes its own temp file; these are what a killed VM or
  # an older release left.
  defp remove_temps(report, root, cutoff) do
    for tree <- ["objects", "entries"],
        path <- files_two_deep(Path.join(root, tree)),
        Path.basename(path) =~ ".tmp",
        reduce: report do
      report ->
        case remove_old(path, cutoff) do
          {:ok, size} -> %{add_freed(report, size) | temp_files: report.temp_files + 1}
          :kept -> report
        end
    end
  end

  defp files_two_deep(dir) do
    for sub <- ls(dir), file <- ls(Path.join(dir, sub)), do: Path.join([dir, sub, file])
  end

  defp ls(dir) do
    case File.ls(dir) do
      {:ok, names} -> Enum.sort(names)
      {:error, _} -> []
    end
  end

  defp remove_old(path, cutoff) do
    with {:ok, %File.Stat{type: :regular, size: size, mtime: mtime}} when mtime <= cutoff <-
           File.stat(path, time: :posix),
         :ok <- File.rm(path) do
      {:ok, size}
    else
      _ -> :kept
    end
  end

  defp add_freed(report, size), do: %{report | freed_bytes: report.freed_bytes + size}

  # ---- what is in use ----------------------------------------------------

  # `{:ok, MapSet of {cli, version}}`.
  defp in_use(opts) do
    sets_root =
      Keyword.get_lazy(opts, :sets_root, fn -> Path.join(Paths.image_root(), "cli-sets") end)

    with {:ok, runs} <- Keyword.get(opts, :live_runs, &live_runs/0).() do
      cutoff = System.os_time(:second) - @in_use_seconds
      recent = Enum.filter(ls(sets_root), &recent?(set_manifest(sets_root, &1), cutoff))
      run_sets = for %{cli_set: set} when is_binary(set) <- runs, do: set
      held = List.wrap(Settings.worker_cli_set_hold())

      from_sets =
        (recent ++ run_sets ++ held)
        |> Enum.uniq()
        |> Enum.flat_map(&set_versions(set_manifest(sets_root, &1)))

      from_runs =
        for %{provider: provider, harness_version: version} <- runs,
            is_binary(provider) and is_binary(version),
            do: {CliSet.provider_cli(provider), version}

      {:ok, MapSet.new(from_sets ++ from_runs)}
    end
  end

  defp live_runs do
    {:ok,
     Run
     |> Ash.Query.filter(state != :finished)
     |> Ash.Query.select([:cli_set, :provider, :harness_version])
     |> Ash.read!()}
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp set_manifest(sets_root, set8), do: Path.join([sets_root, set8, "manifest.json"])

  defp recent?(path, cutoff) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{mtime: mtime}} -> mtime > cutoff
      _ -> false
    end
  end

  defp set_versions(path) do
    with {:ok, text} <- File.read(path),
         {:ok, %{"clis" => clis}} when is_list(clis) <- Jason.decode(text) do
      for %{"name" => name, "version" => version} <- clis, do: {name, version}
    else
      _ -> []
    end
  end

  defp log(%{objects_skipped: skipped} = report) do
    if skipped, do: Logger.warning("CliFetcher.Prune: no object removed: #{skipped}")

    Logger.info(
      "CliFetcher.Prune: removed #{length(report.versions)} version(s), #{report.objects} " <>
        "object(s), #{report.temp_files} temp file(s); freed #{report.freed_bytes} bytes"
    )

    report
  end
end
