defmodule Archeto.Nodes.HomeBundles.Rehydrate do
  @moduledoc """
  Rebuilding a ticket's home clone from the object store (K8S-12, design bd-1ox9yn
  §5.3); `Archeto.Nodes.HomeBundles` is the write side and the overview.

  ## One ticket (`run/2`)

  A clone that is on disk is left as it is (`:present`). Otherwise, from the newest
  manifest of the ticket (`HomeBundles.latest/3`):

    1. the main repo (after a lost cache root, the one `Archeto.Repos.Provisioner`
       just cloned) fetches `origin/<base>` and, when the forge has it,
       `origin/<branch>`;
    2. the bundle, if the manifest names one, is downloaded, its digest checked and
       `git bundle verify`ed there: its prerequisites are forge commits, so a forge
       that lost them is caught here;
    3. the bundle's branch is fetched into the main repo and the branch set to the
       newest of the mirrored tip, the forge's branch and the main repo's own: the
       one the others are ancestors of. Where two diverged, the forge's wins over the
       mirror's (a rebase was pushed after the last mirror) and the mirror's over the
       main repo's (a sync-back older than the last ingest);
    4. the private clone is attached to that branch (`Worktree.attach/3`, layout B,
       no deps seeded: the home clone of a node run is thin) and given
       `origin/<branch>`;
    5. the checkpoint is fetched into the clone's own object store and, when it was
       taken on the tip the branch ended at, re-applied (`Checkout.restore/3`), so the
       uncommitted work reads as uncommitted again. A checkpoint of an older tip is
       kept as a ref only.

  Steps 2-5 run under a marker in the main repo's git dir (`arbiter-rehydrate/<leaf>`),
  removed only once the clone is complete. A clone found while its marker is still
  there (the server died mid-build) is discarded and built again, and a build that
  fails discards what it made, so a half-built clone is never taken for a checkout.
  The lazy rebuilds (`Archeto.Worker.Dispatch`'s resume, `Archeto.Nodes.Recovery`)
  ask `marker_present?/2` before they take a clone that is on disk.
  The marker lives on the same cache root as the clone, so losing one loses both.

  ## At boot (`all/1`)

  `Archeto.Boot.ReconcileSweep` runs it first, before `Archeto.Nodes.Recovery` (which
  collects a run's retained work into its home clone) and the Reconciler (which
  resumes from it), so before `Archeto.Boot.ResumeGate` opens. It waits for the
  Provisioner's current pass (`:provision_timeout_ms`, default 120 s), then rebuilds
  the clone of every ticket that is not closed and has a manifest: `:concurrency`
  (default 4) at a time, each bounded by `:ticket_timeout_ms` (default 120 s), and
  none started past `:boot_timeout_ms` (default 300 s, inside the gate's 10 minute
  ceiling). A ticket not rebuilt here is rebuilt by its next resume
  (`Archeto.Worker.Dispatch`). Primary-only, and nothing at all when mirroring is off.
  """

  alias Archeto.Mergers.LocalCompare
  alias Archeto.Nodes.Checkout
  alias Archeto.Nodes.Checkout.Git
  alias Archeto.Nodes.HomeBundles
  alias Archeto.ObjectStore
  alias Archeto.Repos.Provisioner
  alias Archeto.Tasks.{Issue, Workspace}
  alias Archeto.Worker.{BranchNamer, PrivateClone, Worktree}

  require Ash.Query
  require Logger

  @type status :: :present | :rehydrated

  @marker_dir "arbiter-rehydrate"

  # ---- one ticket ----------------------------------------------------------------------

  @doc """
  Rebuild `ticket`'s home clone if it is not on disk. Options: `:repo` (default the
  ticket's), `:repo_path` (the main repo; default the workspace's `repo_paths`
  entry), `:store`.

  `{:ok, :present | :rehydrated, path}`, or `{:error, reason}`: `:no_bundle` (nothing
  was ever mirrored for the ticket), `:repo_unknown`, `{:no_main_repo, path}`,
  `{:store, reason}`, `{:bundle_digest_mismatch, key}`, `{:prerequisites_missing, out}`,
  `{:missing_commit, sha}`, or what attaching or restoring returned.
  """
  @spec run(Issue.t(), keyword()) :: {:ok, status(), Path.t()} | {:error, term()}
  def run(%Issue{} = ticket, opts \\ []) do
    repo = Keyword.get(opts, :repo) || ticket.repo
    path = Worktree.worktree_path(BranchNamer.derive(ticket))

    with {:ok, repo_path} <- main_repo(ticket, repo, opts) do
      if complete?(path, repo_path) do
        {:ok, :present, path}
      else
        HomeBundles.locked(ticket.id, fn -> run_locked(ticket, repo, repo_path, path, opts) end)
      end
    end
  end

  # Under the ticket's lock: another caller may have rebuilt it while this one waited.
  defp run_locked(ticket, repo, repo_path, path, opts) do
    store = HomeBundles.store_opts(opts)

    if complete?(path, repo_path) do
      {:ok, :present, path}
    else
      case HomeBundles.latest(repo, ticket.id, store: store) do
        {:ok, manifest} -> rebuild(manifest, repo_path, store)
        {:error, :not_found} -> {:error, :no_bundle}
        {:error, reason} -> {:error, {:store, reason}}
      end
    end
  end

  defp main_repo(_ticket, repo, _opts) when not is_binary(repo) or repo == "",
    do: {:error, :repo_unknown}

  defp main_repo(%Issue{} = ticket, repo, opts) do
    case Keyword.get_lazy(opts, :repo_path, fn -> configured_path(ticket, repo) end) do
      path when is_binary(path) ->
        if File.exists?(Path.join(path, ".git")),
          do: {:ok, path},
          else: {:error, {:no_main_repo, path}}

      _ ->
        {:error, :repo_unknown}
    end
  end

  defp configured_path(%Issue{workspace_id: ws_id}, repo) do
    workspace =
      case ws_id && Ash.get(Workspace, ws_id) do
        {:ok, %Workspace{} = ws} -> ws
        _ -> nil
      end

    LocalCompare.repo_path(workspace, repo)
  end

  @doc """
  True when a rebuild of the clone at `path`, from the main repo `repo_path`, was cut
  short: its marker (`arbiter-rehydrate/<leaf>` in the main repo's git dir) is still
  there. The server died mid-build, or the boot step's per-ticket timeout killed it
  (`all/1`), so the clone on disk may lack its checkpoint and uncommitted work.
  `run/2` discards such a clone and builds it again; a caller that would take a clone
  because it is on disk asks this first.
  """
  @spec marker_present?(Path.t(), Path.t() | nil) :: boolean()
  def marker_present?(path, repo_path) when is_binary(path) and is_binary(repo_path),
    do: File.exists?(marker(repo_path, path))

  def marker_present?(_path, _repo_path), do: false

  # A checkout is there, and no rebuild of it was cut short.
  defp complete?(path, repo_path) do
    File.exists?(Path.join(path, ".git")) and not marker_present?(path, repo_path)
  end

  defp marker(repo_path, path) do
    git_dir =
      case Git.git_dir(repo_path) do
        {:ok, dir} -> dir
        _ -> Path.join(repo_path, ".git")
      end

    Path.join([git_dir, @marker_dir, Path.basename(path)])
  end

  defp rebuild(manifest, repo_path, store) do
    path = Worktree.worktree_path(manifest.branch)
    marker = marker(repo_path, path)

    # A clone left half built by a rebuild the server died in: start again.
    if File.exists?(marker), do: PrivateClone.discard(path, repo_path)

    File.mkdir_p!(Path.dirname(marker))
    File.write!(marker, manifest.run <> "\n")

    result =
      try do
        build(manifest, repo_path, path, store)
      rescue
        e -> {:error, {:raised, Exception.message(e)}}
      end

    case result do
      {:ok, path} ->
        File.rm(marker)
        Logger.info("HomeBundles: rebuilt the home clone of #{manifest.ticket} at #{path}")
        {:ok, :rehydrated, path}

      {:error, reason} = error ->
        _ = PrivateClone.discard(path, repo_path)
        File.rm(marker)

        Logger.warning(
          "HomeBundles: could not rebuild the home clone of #{manifest.ticket}: " <>
            inspect(reason, limit: 10)
        )

        error
    end
  end

  defp build(manifest, repo_path, path, store) do
    {:ok, main_git} = Git.git_dir(repo_path)
    fetch_forge(repo_path, manifest)

    with {:ok, bundle} <- download(manifest, store) do
      try do
        with :ok <- verify(main_git, bundle),
             {:ok, mirrored} <- mirrored_tip(main_git, manifest, bundle, path),
             tip = pick_tip(main_git, mirrored, manifest),
             {:ok, _} <-
               Git.run(["update-ref", "refs/heads/" <> manifest.branch, tip],
                 git_dir: main_git
               ),
             {:ok, ^path} <-
               Worktree.attach(repo_path, manifest.branch,
                 layout: :private_clone,
                 base: manifest.base,
                 seed: false
               ),
             {:ok, clone_git} <- Git.git_dir(path),
             :ok <- copy_forge_branch(main_git, clone_git, manifest.branch),
             :ok <- checkpoint(path, clone_git, manifest, bundle, tip) do
          {:ok, path}
        else
          {:ok, other} when is_binary(other) -> {:error, {:unexpected_path, other}}
          {:error, {:git, _code, out}} -> {:error, {:git_failed, out}}
          {:error, _} = error -> error
        end
      after
        if bundle, do: File.rm(bundle)
      end
    end
  end

  # Best effort: a fresh main repo already holds `origin/<base>`, and a branch never
  # pushed has no `origin/<branch>`. What the bundle needs is checked by `verify/2`.
  defp fetch_forge(repo_path, manifest) do
    _ = Worktree.fetch_origin(repo_path, manifest.base)
    _ = Worktree.fetch_origin(repo_path, manifest.branch)
    :ok
  end

  defp download(%{bundle: nil}, _store), do: {:ok, nil}

  # Into a scratch file, which is removed again unless it is returned: a download cut
  # short or one whose digest is not the manifest's leaves nothing behind.
  defp download(%{bundle: key, bundle_sha256: digest}, store) do
    path = HomeBundles.scratch_file("rehydrate", ".bundle")

    case save(key, path, store) do
      :ok ->
        if HomeBundles.file_sha256(path) == digest do
          {:ok, path}
        else
          _ = File.rm(path)
          {:error, {:bundle_digest_mismatch, key}}
        end

      {:error, reason} ->
        _ = File.rm(path)
        {:error, {:store, reason}}
    end
  end

  # A failure while enumerating the object raises (`ObjectStore.stream/2`).
  defp save(key, path, store) do
    with {:ok, stream} <- ObjectStore.stream(key, store) do
      _ = Enum.into(stream, File.stream!(path))
      :ok
    end
  rescue
    e -> {:error, {:download_failed, Exception.message(e)}}
  end

  defp verify(_main_git, nil), do: :ok

  defp verify(main_git, bundle) do
    case Git.run(["bundle", "verify", bundle], git_dir: main_git) do
      {:ok, _} -> :ok
      {:error, {:git, _, out}} -> {:error, {:prerequisites_missing, out}}
    end
  end

  # The mirrored tip, in the main repo's object store: fetched from the bundle when
  # the bundle carries the branch, else already there (the forge had it).
  defp mirrored_tip(main_git, manifest, bundle, path) do
    branch_ref = "refs/heads/" <> manifest.branch
    sha = Map.fetch!(manifest.refs, branch_ref)
    temp = "refs/arbiter/rehydrate/" <> Path.basename(path)

    with :ok <- fetch_branch(main_git, bundle, branch_ref, temp) do
      _ = Git.run(["update-ref", "-d", temp], git_dir: main_git)

      if Git.exists?(main_git, sha <> "^{commit}"),
        do: {:ok, sha},
        else: {:error, {:missing_commit, sha}}
    end
  end

  defp fetch_branch(_main_git, nil, _branch_ref, _temp), do: :ok

  defp fetch_branch(main_git, bundle, branch_ref, temp) do
    if carries?(main_git, bundle, branch_ref) do
      case Git.run(["fetch", "-q", "--no-tags", bundle, "+#{branch_ref}:#{temp}"],
             git_dir: main_git
           ) do
        {:ok, _} -> :ok
        {:error, {:git, _, out}} -> {:error, {:bundle_fetch_failed, out}}
      end
    else
      :ok
    end
  end

  defp carries?(git_dir, bundle, ref) do
    case Git.run(["bundle", "list-heads", bundle], git_dir: git_dir) do
      {:ok, out} ->
        out |> String.split("\n", trim: true) |> Enum.any?(&String.ends_with?(&1, " " <> ref))

      _ ->
        false
    end
  end

  defp pick_tip(main_git, mirrored, %{branch: branch, ticket: ticket}) do
    local = Git.rev_parse(main_git, "refs/heads/" <> branch)
    forge = Git.rev_parse(main_git, "refs/remotes/origin/" <> branch)

    mirrored
    |> newer(local, main_git, :keep)
    |> newer(forge, main_git, {:take, ticket})
  end

  # The newer of two tips: the one the other is an ancestor of. Diverged: `:keep` the
  # current one, or `{:take, _}` the other.
  defp newer(current, nil, _git_dir, _diverged), do: current
  defp newer(current, current, _git_dir, _diverged), do: current

  defp newer(current, other, git_dir, diverged) do
    cond do
      HomeBundles.ancestor?(git_dir, current, other) ->
        other

      HomeBundles.ancestor?(git_dir, other, current) ->
        current

      diverged == :keep ->
        current

      true ->
        {:take, ticket} = diverged

        Logger.warning(
          "HomeBundles: #{ticket}'s mirrored head #{current} and the forge's #{other} " <>
            "diverged; rebuilding on the forge's (the mirror's commits stay in the " <>
            "object store and under the checkpoint ref)"
        )

        other
    end
  end

  defp copy_forge_branch(main_git, clone_git, branch) do
    ref = "refs/remotes/origin/" <> branch

    case Git.rev_parse(main_git, ref) do
      nil ->
        :ok

      sha ->
        with {:ok, _} <- Git.run(["update-ref", ref, sha], git_dir: clone_git), do: :ok
    end
  end

  defp checkpoint(path, clone_git, manifest, bundle, tip) do
    ref = Checkout.checkpoint_ref(manifest.run)

    case Map.get(manifest.refs, ref) do
      nil ->
        :ok

      sha ->
        with :ok <- fetch_checkpoint(clone_git, bundle, ref, sha) do
          if Git.rev_parse(clone_git, sha <> "^") == tip,
            do: restore(path, manifest),
            else: :ok
        end
    end
  end

  # A checkpoint is never on the forge, so it always travels in the bundle.
  defp fetch_checkpoint(_clone_git, nil, _ref, sha), do: {:error, {:missing_commit, sha}}

  defp fetch_checkpoint(clone_git, bundle, ref, sha) do
    with {:ok, _} <-
           Git.run(["fetch", "-q", "--no-tags", bundle, "+#{ref}:#{ref}"],
             git_dir: clone_git
           ),
         ^sha <- Git.rev_parse(clone_git, ref) do
      :ok
    else
      {:error, {:git, _, out}} -> {:error, {:bundle_fetch_failed, out}}
      _ -> {:error, {:missing_commit, sha}}
    end
  end

  defp restore(path, manifest) do
    case Checkout.restore(path, manifest.run, manifest.branch) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:restore_failed, reason}}
    end
  end

  # ---- at boot -------------------------------------------------------------------------

  @doc """
  The boot step (see the moduledoc). Options: `:primary?` (default
  `Archeto.SingleInstance.primary?/0`), `:enabled`, `:store`, `:await_repos` (a
  0-arity fun in place of waiting for the Provisioner), `:concurrency`,
  `:ticket_timeout_ms`, `:boot_timeout_ms`, `:provision_timeout_ms`.

  `{:ok, %{ticket_id => :present | :rehydrated | {:error, reason}}}` for every
  ticket that is not closed and has a manifest, or `{:ok, :skipped}`. Never raises.
  """
  @spec all(keyword()) :: {:ok, %{String.t() => term()} | :skipped}
  def all(opts \\ []) do
    primary? = Keyword.get_lazy(opts, :primary?, &Archeto.SingleInstance.primary?/0)

    if primary? and HomeBundles.enabled?(opts) do
      {:ok, sweep(opts)}
    else
      {:ok, :skipped}
    end
  rescue
    e ->
      Logger.warning(
        "HomeBundles: the boot rebuild failed (the sweep goes on): " <>
          Exception.message(e)
      )

      {:ok, %{}}
  end

  defp sweep(opts) do
    await_repos(opts)

    case HomeBundles.owners(opts) do
      {:ok, []} ->
        %{}

      {:ok, owners} ->
        report = owners |> open_tickets() |> rebuild_all(opts)
        log_report(report)
        report

      {:error, reason} ->
        Logger.warning("HomeBundles: cannot list the object store at boot: #{inspect(reason)}")
        %{}
    end
  end

  defp await_repos(opts) do
    case Keyword.get(opts, :await_repos) do
      fun when is_function(fun, 0) -> fun.()
      _ -> await_provisioner(timeout(opts, :provision_timeout_ms, 120_000))
    end
  end

  defp await_provisioner(timeout) do
    if GenServer.whereis(Provisioner) do
      case Provisioner.await(Provisioner, timeout) do
        :ok ->
          :ok

        {:error, {:failed, names}} ->
          Logger.warning(
            "HomeBundles: rebuilding home clones although repos failed to provision: " <>
              Enum.join(names, ", ")
          )
      end
    end

    :ok
  catch
    :exit, reason ->
      Logger.warning(
        "HomeBundles: repo provisioning did not finish (#{inspect(reason, limit: 5)}); " <>
          "rebuilding home clones against what is there"
      )

      :ok
  end

  # `{ticket, repo}` for each ticket that is not closed; one repo per ticket (its own,
  # when it has bundles under several).
  defp open_tickets(owners) do
    ids = owners |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    tickets =
      Issue
      |> Ash.Query.filter(id in ^ids and state != :closed)
      |> Ash.read!()
      |> Map.new(&{&1.id, &1})

    owners
    |> Enum.filter(fn {_repo, id} -> Map.has_key?(tickets, id) end)
    |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
    |> Enum.map(fn {id, repos} ->
      ticket = Map.fetch!(tickets, id)
      {ticket, if(ticket.repo in repos, do: ticket.repo, else: hd(repos))}
    end)
  end

  defp rebuild_all(pairs, opts) do
    deadline = now() + timeout(opts, :boot_timeout_ms, 300_000)

    pairs
    |> Task.async_stream(&rebuild_one(&1, deadline, opts),
      max_concurrency: max(timeout(opts, :concurrency, 4), 1),
      timeout: timeout(opts, :ticket_timeout_ms, 120_000),
      on_timeout: :kill_task,
      ordered: false,
      zip_input_on_exit: true
    )
    |> Enum.reduce(%{}, fn
      {:ok, {id, outcome}}, acc ->
        Map.put(acc, id, outcome)

      {:exit, {{ticket, _repo}, reason}}, acc ->
        Map.put(acc, ticket.id, {:error, {:exit, reason}})
    end)
  end

  defp rebuild_one({ticket, repo}, deadline, opts) do
    outcome =
      if now() > deadline do
        {:error, :boot_budget}
      else
        case run(ticket, Keyword.put(opts, :repo, repo)) do
          {:ok, status, _path} -> status
          {:error, _} = error -> error
        end
      end

    {ticket.id, outcome}
  end

  defp log_report(report) do
    {failed, done} =
      Enum.split_with(report, fn {_id, outcome} -> match?({:error, _}, outcome) end)

    rebuilt = for {id, :rehydrated} <- done, do: id

    if rebuilt != [],
      do:
        Logger.info(
          "HomeBundles: rebuilt #{length(rebuilt)} home clone(s) at boot: #{Enum.join(rebuilt, ", ")}"
        )

    for {id, {:error, reason}} <- failed do
      Logger.warning(
        "HomeBundles: #{id}'s home clone was not rebuilt at boot (its resume tries again): " <>
          inspect(reason, limit: 10)
      )
    end

    :ok
  end

  defp timeout(opts, key, default),
    do: Keyword.get_lazy(opts, key, fn -> HomeBundles.setting(key, default) end)

  defp now, do: System.monotonic_time(:millisecond)
end
