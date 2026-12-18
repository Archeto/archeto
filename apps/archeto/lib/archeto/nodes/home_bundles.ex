defmodule Archeto.Nodes.HomeBundles do
  @moduledoc """
  Home-clone durability (K8S-12, design bd-1ox9yn §5.2-5.3): the home clone's
  unpushed work, mirrored to the object store as thin git bundles, and the clone
  rebuilt from them when the cache root is gone. `docs/home-clone-durability.md`
  is the operator's view.

  Under `remote_only` the server's per-ticket home clone (a private clone,
  `Archeto.Worker.PrivateClone`) is the only server-side copy of node-produced work
  that is not pushed yet: an ingest (`Archeto.Nodes.Checkout.ingest/2`) lands the
  run's branch there and keeps its uncommitted state at
  `refs/arbiter/checkpoint/<run>`. The clone lives on the cache root, which a pod
  does not keep across a restart.

  ## Mirror

  `mirror/2` writes, under `bundles/<repo>/<ticket>/<run>/` (each segment
  `URI.encode_www_form/1`-encoded, so a repo named `owner/name` is one segment):

    * `<sha256>.bundle`: a **thin** git bundle of `refs/heads/<branch>` and the
      run's checkpoint ref whose basis is the forge head (`^origin/<base>`, plus
      `^origin/<branch>` once the branch is pushed and the tip descends from it), so
      it carries only what the forge does not have. None is written when the forge
      already has everything.
    * `manifest.json`: the refs and their shas, the basis, the bundle's key, digest
      and size, the event that wrote it and when.

  The bundle goes first, under a content-addressed key, then the manifest (the
  commit point: one `PUT`, atomic on both backends), then any older bundle of the
  run is deleted, so a crash at any step leaves a manifest naming a bundle that
  exists. One ticket's mirrors and rebuilds are serialized (`:global.trans/3`), and
  each reads the clone as it is when it runs, so a late one never writes an older
  state over a newer one.

  It runs after every ingest and every checkpoint (`Archeto.Nodes.Checkout`, when
  the checkout context names the ticket and repo; the ingest is acknowledged to the
  node only after it) and after a Worker's or a ReviewGate's sync-back
  (`mirror_after_sync/5`, in the background). A failed mirror is logged and never
  fails what triggered it; the next one writes the whole state again. Each is
  reported as a `[:archeto, :home_bundles, :mirror]` telemetry event (see
  `mirror/2`). **No WIP ref is pushed to the forge.**

  ## Rehydrate

  `rehydrate/2` (`Archeto.Nodes.HomeBundles.Rehydrate`) rebuilds a missing clone
  from a fresh main repo, the forge and the newest manifest's bundle, and re-applies
  the checkpoint. `rehydrate_all/1` is the boot step: `Archeto.Boot.ReconcileSweep`
  runs it first, before node recovery and the Reconciler, so before
  `Archeto.Boot.ResumeGate` opens. Two callers rebuild lazily as well: a resume
  (`Archeto.Worker.Dispatch`) that finds no clone rehydrates it instead of refusing
  with `:no_outpost`, and node recovery (`Archeto.Nodes.Recovery.context/1`) instead
  of answering `:no_home_clone`.

  ## Expiry

  `expire/1` deletes a ticket's bundles once it has been closed for the grace period
  (default 7 days; a reopened ticket keeps them), and those of a ticket that no
  longer exists. `Archeto.Nodes.HomeBundles.Expirer` runs it hourly.

  ## Configuration

  `config :archeto, :home_bundles`:

    * `:enabled`: `true`, `false` or `:auto` (default). `:auto` reads
      `WARDMAST_HOME_BUNDLES` (`on` / `off`), and without it is on exactly when the
      object store is S3 (`WARDMAST_OBJECT_STORE=s3`), the deployment whose cache
      root is not expected to survive. A host install on the default `Local` store
      keeps its clones on its own disk and writes nothing.
    * `:store`: options for every `Archeto.ObjectStore` call (`config: %Config{}`).
    * `:grace_ms`, and for the boot step `:provision_timeout_ms`,
      `:ticket_timeout_ms`, `:boot_timeout_ms` and `:concurrency`
      (see `Archeto.Nodes.HomeBundles.Rehydrate`).
  """

  alias Archeto.Nodes.Checkout
  alias Archeto.Nodes.Checkout.Git
  alias Archeto.Nodes.HomeBundles.Rehydrate
  alias Archeto.ObjectStore
  alias Archeto.Tasks.Issue
  alias Archeto.Worker.PrivateClone
  alias Archeto.Worker.ReviewGate

  require Ash.Query
  require Logger

  @root "bundles/"
  @manifest "manifest.json"
  @version 1
  @default_grace_ms :timer.hours(24 * 7)

  @fields [
    :version,
    :ticket,
    :repo,
    :run,
    :branch,
    :base,
    :refs,
    :basis,
    :bundle,
    :bundle_sha256,
    :bundle_bytes,
    :event,
    :written_at
  ]

  @type manifest :: %{
          version: pos_integer(),
          ticket: String.t(),
          repo: String.t(),
          run: String.t(),
          branch: String.t(),
          base: String.t(),
          refs: %{String.t() => String.t()},
          basis: %{String.t() => String.t()},
          bundle: String.t() | nil,
          bundle_sha256: String.t() | nil,
          bundle_bytes: non_neg_integer(),
          event: String.t(),
          written_at: String.t()
        }

  # ---- configuration -------------------------------------------------------------------

  @doc """
  Whether mirroring (and the boot rebuild) is on: `opts[:enabled]`, else the
  `:enabled` setting, where `:auto` defers to `WARDMAST_HOME_BUNDLES` and then to the
  object store backend (see the moduledoc).
  """
  @spec enabled?(keyword()) :: boolean()
  def enabled?(opts \\ []) do
    case Keyword.get_lazy(opts, :enabled, fn -> setting(:enabled, :auto) end) do
      flag when is_boolean(flag) -> flag
      _auto -> env_enabled?()
    end
  end

  defp env_enabled? do
    case env("WARDMAST_HOME_BUNDLES") do
      value when value in ["on", "true", "1", "yes"] -> true
      value when value in ["off", "false", "0", "no"] -> false
      _ -> env("WARDMAST_OBJECT_STORE") == "s3"
    end
  end

  defp env(name), do: (Archeto.Env.get(name) || "") |> String.trim() |> String.downcase()

  @doc false
  @spec setting(atom(), term()) :: term()
  def setting(key, default) do
    case Keyword.get(Application.get_env(:archeto, :home_bundles, []), key) do
      nil -> default
      value -> value
    end
  end

  @doc false
  @spec store_opts(keyword()) :: keyword()
  def store_opts(opts), do: Keyword.get_lazy(opts, :store, fn -> setting(:store, []) end)

  # ---- keys ----------------------------------------------------------------------------

  @doc "Every bundle and manifest of `ticket` in `repo` lives under this prefix."
  @spec ticket_prefix(String.t(), String.t()) :: String.t()
  def ticket_prefix(repo, ticket), do: @root <> segment(repo) <> "/" <> segment(ticket) <> "/"

  @doc "The prefix of one run's bundle and manifest."
  @spec run_prefix(String.t(), String.t(), String.t()) :: String.t()
  def run_prefix(repo, ticket, run), do: ticket_prefix(repo, ticket) <> segment(run) <> "/"

  defp segment(value), do: URI.encode_www_form(to_string(value))

  # `bundles/<repo>/<ticket>/<run>/manifest.json` -> `{repo, ticket}`.
  defp manifest_owner(@root <> rest) do
    case String.split(rest, "/") do
      [repo, ticket, _run, @manifest] ->
        {URI.decode_www_form(repo), URI.decode_www_form(ticket)}

      _ ->
        nil
    end
  end

  defp manifest_owner(_key), do: nil

  # `bundles/<repo>/<ticket>/...` -> `{repo, ticket}`, for any object.
  defp object_owner(@root <> rest) do
    case String.split(rest, "/") do
      [repo, ticket | [_ | _]] -> {URI.decode_www_form(repo), URI.decode_www_form(ticket)}
      _ -> nil
    end
  end

  defp object_owner(_key), do: nil

  # ---- mirror --------------------------------------------------------------------------

  @doc """
  Mirror the clone at `home` (see the moduledoc). Options: `:ticket`, `:repo` and
  `:run` (required), `:event` (`:ingest`, `:checkpoint`, `:sync_back`, ...),
  `:branch` and `:base` (default: the clone's own markers), `:enabled`, `:store`.

  `{:ok, manifest}`, `{:ok, :disabled}`, or `{:error, reason}` with nothing new
  published (the run's previous manifest, if any, still stands).

  Every mirror that runs (mirroring on) is reported as a
  `[:archeto, :home_bundles, :mirror]` telemetry event: measurements `bundle_bytes`
  (0 for no bundle, or a failure) and `duration` (native time units), metadata
  `ticket`, `repo`, `run`, `event` and `result` (`:ok` or `{:error, reason}`).
  """
  @spec mirror(Path.t(), keyword()) :: {:ok, manifest() | :disabled} | {:error, term()}
  def mirror(home, opts) when is_binary(home) do
    ticket = Keyword.fetch!(opts, :ticket)
    repo = Keyword.fetch!(opts, :repo)
    run = Keyword.fetch!(opts, :run)

    if enabled?(opts) do
      started = System.monotonic_time()
      owner = %{ticket: ticket, repo: repo, run: run}
      result = locked(ticket, fn -> do_mirror(home, owner, opts) end)
      report(result, Map.put(owner, :event, Keyword.get(opts, :event, :mirror)), started)
      result
    else
      {:ok, :disabled}
    end
  end

  defp report(result, metadata, started) do
    {bytes, outcome} =
      case result do
        {:ok, %{bundle_bytes: bytes}} when is_integer(bytes) -> {bytes, :ok}
        {:ok, _} -> {0, :ok}
        other -> {0, other}
      end

    :telemetry.execute(
      [:archeto, :home_bundles, :mirror],
      %{bundle_bytes: bytes, duration: System.monotonic_time() - started},
      Map.put(metadata, :result, outcome)
    )
  end

  @doc """
  `mirror/2` for a caller that must not wait on the object store: run in
  `Archeto.TaskSupervisor`, its failure logged. `{:ok, pid}` of that task, or
  `:ignored` (no-op) when mirroring is off, an owner is missing, or `home` is not a
  private clone.
  """
  @spec mirror_async(Path.t() | nil, keyword()) :: {:ok, pid()} | :ignored
  def mirror_async(home, opts) do
    if is_binary(home) and is_binary(opts[:ticket]) and is_binary(opts[:repo]) and
         is_binary(opts[:run]) and enabled?(opts) and PrivateClone.clone?(home) do
      Task.Supervisor.start_child(Archeto.TaskSupervisor, fn -> mirror_logged(home, opts) end)
    else
      :ignored
    end
  end

  @doc """
  Mirror a home clone after a sync-back carried its branch into the main repo: a
  Worker at the end of its run and before it opens a PR, a ReviewGate after a fix
  round's push. `mirror_async/2` under the ticket `task_id` belongs to (a pass's
  synthetic `<ticket>#review...` id is its base's), `repo` and `run` (`"sync-back"`
  when the caller has none), recorded as `event` (default `:sync_back`). `:ignored`
  without a task, or for the `"unknown"` repo a Worker or gate started without one
  carries.
  """
  @spec mirror_after_sync(
          Path.t() | nil,
          String.t() | nil,
          String.t() | nil,
          String.t() | nil,
          atom()
        ) :: {:ok, pid()} | :ignored
  def mirror_after_sync(path, task_id, repo, run, event \\ :sync_back) do
    if is_binary(task_id) and task_id != "" and is_binary(repo) and repo not in ["", "unknown"] do
      mirror_async(path,
        ticket: ReviewGate.base_task_id(task_id),
        repo: repo,
        run: if(is_binary(run) and run != "", do: run, else: "sync-back"),
        event: event
      )
    else
      :ignored
    end
  end

  @doc """
  `mirror/2` with its failure logged rather than returned: what an ingest or a
  checkpoint calls, since neither may fail because the store did. Returns what
  `mirror/2` returned.
  """
  @spec mirror_logged(Path.t(), keyword()) :: {:ok, manifest() | :disabled} | {:error, term()}
  def mirror_logged(home, opts) do
    case mirror(home, opts) do
      {:ok, _} = ok ->
        ok

      {:error, reason} = error ->
        Logger.warning(
          "HomeBundles: could not mirror #{opts[:ticket]} (run #{opts[:run]}, " <>
            "#{opts[:event]}) to the object store: #{inspect(reason, limit: 10)}"
        )

        error
    end
  rescue
    e ->
      Logger.warning("HomeBundles: mirror of #{opts[:ticket]} raised: #{Exception.message(e)}")
      {:error, {:raised, Exception.message(e)}}
  end

  defp do_mirror(home, %{ticket: ticket, repo: repo, run: run}, opts) do
    with {:ok, git_dir} <- Git.git_dir(home),
         {:ok, branch} <- branch_of(home, opts),
         base = Keyword.get(opts, :base) || PrivateClone.base(home) || "main",
         {:ok, refs} <- mirrored_refs(git_dir, branch, run),
         basis = basis(git_dir, branch, base, refs),
         {:ok, bundle} <- build_bundle(git_dir, refs, basis) do
      manifest = %{
        version: @version,
        ticket: ticket,
        repo: repo,
        run: run,
        branch: branch,
        base: base,
        refs: refs,
        basis: basis,
        bundle: nil,
        bundle_sha256: nil,
        bundle_bytes: 0,
        event: to_string(Keyword.get(opts, :event, :mirror)),
        written_at: DateTime.to_iso8601(DateTime.utc_now())
      }

      try do
        publish(manifest, bundle, store_opts(opts))
      after
        if bundle, do: File.rm(bundle.path)
      end
    end
  end

  defp branch_of(home, opts) do
    case Keyword.get(opts, :branch) || PrivateClone.branch(home) do
      branch when is_binary(branch) and branch != "" -> {:ok, branch}
      _ -> {:error, :no_branch}
    end
  end

  # The branch tip and, when the run has one, its checkpoint.
  defp mirrored_refs(git_dir, branch, run) do
    branch_ref = "refs/heads/" <> branch

    case Git.rev_parse(git_dir, branch_ref) do
      nil ->
        {:error, :no_branch}

      tip ->
        checkpoint = Checkout.checkpoint_ref(run)

        refs =
          case Git.rev_parse(git_dir, checkpoint) do
            nil -> %{branch_ref => tip}
            sha -> %{branch_ref => tip, checkpoint => sha}
          end

        {:ok, refs}
    end
  end

  # What the forge is known to hold: `origin/<base>`, and `origin/<branch>` when the
  # tip descends from it (a branch someone rewrote on the forge is no basis: the
  # bundle must not lean on a commit the forge may have dropped).
  defp basis(git_dir, branch, base, refs) do
    tip = Map.fetch!(refs, "refs/heads/" <> branch)
    base_ref = "refs/remotes/origin/" <> base
    branch_ref = "refs/remotes/origin/" <> branch

    for ref <- Enum.uniq([base_ref, branch_ref]),
        sha <- [Git.rev_parse(git_dir, ref)],
        is_binary(sha),
        ref == base_ref or ancestor?(git_dir, sha, tip),
        into: %{},
        do: {ref, sha}
  end

  @doc false
  @spec ancestor?(Path.t(), String.t(), String.t()) :: boolean()
  def ancestor?(git_dir, ancestor, descendant) do
    match?(
      {:ok, _},
      Git.run(["merge-base", "--is-ancestor", ancestor, descendant], git_dir: git_dir)
    )
  end

  # `nil` when the forge already has every commit; else the bundle file, its digest
  # and its size.
  defp build_bundle(git_dir, refs, basis) do
    nots = basis |> Map.values() |> Enum.uniq() |> Enum.map(&("^" <> &1))
    tips = refs |> Map.values() |> Enum.uniq()

    case Git.run(["rev-list", "--count"] ++ tips ++ nots, git_dir: git_dir) do
      {:ok, "0"} -> {:ok, nil}
      {:ok, _} -> create_bundle(git_dir, Map.keys(refs) ++ nots)
      {:error, {:git, _, out}} -> {:error, {:bundle_failed, out}}
    end
  end

  defp create_bundle(git_dir, args) do
    path = scratch_file("mirror", ".bundle")

    case Git.run(["bundle", "create", path] ++ args, git_dir: git_dir) do
      {:ok, _} ->
        {:ok, %{path: path, sha256: file_sha256(path), bytes: File.stat!(path).size}}

      {:error, {:git, _, out}} ->
        File.rm(path)
        {:error, {:bundle_failed, out}}
    end
  end

  @doc false
  @spec scratch_file(String.t(), String.t()) :: Path.t()
  def scratch_file(kind, ext) do
    dir = Path.join(Archeto.Config.Paths.scratch_root(), "home-bundles")
    File.mkdir_p!(dir)
    Path.join(dir, "#{kind}-#{System.unique_integer([:positive])}#{ext}")
  end

  @doc false
  @spec file_sha256(Path.t()) :: String.t()
  def file_sha256(path) do
    path
    |> File.stream!(65_536)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  # Bundle, then manifest, then the run's older bundles.
  defp publish(manifest, bundle, store) do
    prefix = run_prefix(manifest.repo, manifest.ticket, manifest.run)

    with {:ok, manifest} <- put_bundle(prefix, manifest, bundle, store),
         :ok <- ObjectStore.put(prefix <> @manifest, Jason.encode!(encode(manifest)), store) do
      drop_older_bundles(prefix, manifest.bundle, store)
      {:ok, manifest}
    end
  end

  defp put_bundle(_prefix, manifest, nil, _store), do: {:ok, manifest}

  defp put_bundle(prefix, manifest, bundle, store) do
    key = prefix <> bundle.sha256 <> ".bundle"
    body = File.stream!(bundle.path, 1_048_576)

    case ObjectStore.put(key, body, Keyword.put(store, :content_length, bundle.bytes)) do
      :ok ->
        {:ok, %{manifest | bundle: key, bundle_sha256: bundle.sha256, bundle_bytes: bundle.bytes}}

      {:error, _} = error ->
        error
    end
  end

  defp drop_older_bundles(prefix, keep, store) do
    with {:ok, entries} <- ObjectStore.list(prefix, store) do
      for %{key: key} <- entries, String.ends_with?(key, ".bundle"), key != keep do
        _ = ObjectStore.delete(key, store)
      end
    end

    :ok
  end

  defp encode(manifest), do: Map.new(@fields, &{Atom.to_string(&1), Map.get(manifest, &1)})

  @doc false
  @spec decode(binary()) :: {:ok, manifest()} | {:error, term()}
  def decode(json) do
    case Jason.decode(json) do
      {:ok, %{"version" => @version, "ticket" => t, "refs" => %{}} = map} when is_binary(t) ->
        {:ok, Map.new(@fields, &{&1, Map.get(map, Atom.to_string(&1))})}

      {:ok, _} ->
        {:error, :bad_manifest}

      {:error, _} ->
        {:error, :bad_manifest}
    end
  end

  # ---- reading manifests ---------------------------------------------------------------

  @doc """
  The newest manifest (by `written_at`) across the runs of `ticket` in `repo`:
  `{:ok, manifest}`, `{:error, :not_found}`, or the store's error. An unreadable
  manifest is skipped.
  """
  @spec latest(String.t(), String.t(), keyword()) :: {:ok, manifest()} | {:error, term()}
  def latest(repo, ticket, opts \\ []) do
    store = store_opts(opts)

    with {:ok, entries} <- ObjectStore.list(ticket_prefix(repo, ticket), store) do
      entries
      |> Enum.filter(&String.ends_with?(&1.key, "/" <> @manifest))
      |> Enum.flat_map(&read_manifest(&1.key, store))
      |> Enum.max_by(&written_at/1, DateTime, fn -> nil end)
      |> case do
        nil -> {:error, :not_found}
        manifest -> {:ok, manifest}
      end
    end
  end

  defp read_manifest(key, store) do
    with {:ok, body} <- ObjectStore.get(key, store),
         {:ok, manifest} <- decode(body) do
      [manifest]
    else
      error ->
        Logger.warning("HomeBundles: skipping unreadable manifest #{key}: #{inspect(error)}")
        []
    end
  end

  defp written_at(%{written_at: at}) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> dt
      _ -> ~U[1970-01-01 00:00:00Z]
    end
  end

  defp written_at(_), do: ~U[1970-01-01 00:00:00Z]

  @doc """
  Every `{repo, ticket}` with at least one manifest in the store:
  `{:ok, [{repo, ticket}]}`, or the store's error.
  """
  @spec owners(keyword()) :: {:ok, [{String.t(), String.t()}]} | {:error, term()}
  def owners(opts \\ []) do
    with {:ok, entries} <- ObjectStore.list(@root, store_opts(opts)) do
      {:ok, entries |> Enum.map(&manifest_owner(&1.key)) |> Enum.reject(&is_nil/1) |> Enum.uniq()}
    end
  end

  # ---- rehydrate -----------------------------------------------------------------------

  @doc "Rebuild `ticket`'s missing home clone. See `Archeto.Nodes.HomeBundles.Rehydrate.run/2`."
  @spec rehydrate(Issue.t(), keyword()) :: {:ok, Path.t()} | {:error, term()}
  def rehydrate(%Issue{} = ticket, opts \\ []) do
    case Rehydrate.run(ticket, opts) do
      {:ok, _status, path} -> {:ok, path}
      {:error, _} = error -> error
    end
  end

  @doc "The boot step. See `Archeto.Nodes.HomeBundles.Rehydrate.all/1`."
  @spec rehydrate_all(keyword()) :: {:ok, %{String.t() => term()} | :skipped}
  def rehydrate_all(opts \\ []), do: Rehydrate.all(opts)

  @doc false
  # One ticket's mirrors and rebuilds, one at a time on this node.
  @spec locked(String.t(), (-> result)) :: result when result: term()
  def locked(ticket, fun), do: :global.trans({{__MODULE__, ticket}, self()}, fun, [node()])

  # ---- expiry --------------------------------------------------------------------------

  @doc """
  Delete the bundles of every ticket closed for at least `:grace_ms` (default the
  `:grace_ms` setting, 7 days) before `:now`, and of every ticket that no longer
  exists. Returns `{:ok, ticket_ids}` (those whose bundles went), or the store's error.
  """
  @spec expire(keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def expire(opts \\ []) do
    store = store_opts(opts)
    grace_ms = Keyword.get_lazy(opts, :grace_ms, fn -> setting(:grace_ms, @default_grace_ms) end)
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    with {:ok, entries} <- ObjectStore.list(@root, store) do
      groups =
        entries
        |> Enum.flat_map(fn %{key: key} ->
          case object_owner(key) do
            nil -> []
            owner -> [{owner, key}]
          end
        end)
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

      tickets = tickets_by_id(groups |> Map.keys() |> Enum.map(&elem(&1, 1)))

      expired =
        for {{_repo, ticket}, keys} <- Enum.sort(groups),
            expired?(Map.get(tickets, ticket), now, grace_ms) do
          Enum.each(keys, &ObjectStore.delete(&1, store))
          Logger.info("HomeBundles: expired the bundles of #{ticket} (#{length(keys)} objects)")
          ticket
        end

      {:ok, Enum.uniq(expired)}
    end
  end

  defp tickets_by_id([]), do: %{}

  defp tickets_by_id(ids) do
    Issue
    |> Ash.Query.filter(id in ^Enum.uniq(ids))
    |> Ash.read!()
    |> Map.new(&{&1.id, &1})
  end

  defp expired?(nil, _now, _grace_ms), do: true

  defp expired?(%Issue{state: :closed, closed_at: %DateTime{} = at}, now, grace_ms),
    do: DateTime.diff(now, at, :millisecond) >= grace_ms

  defp expired?(%Issue{state: :closed, closed_at: nil}, _now, _grace_ms), do: true
  defp expired?(%Issue{}, _now, _grace_ms), do: false
end
