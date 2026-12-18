defmodule Archeto.Nodes.HomeBundlesTest do
  @moduledoc """
  K8S-12 (design bd-1ox9yn §5.2-5.3): the home clone's unpushed branch and checkpoint
  mirrored to the object store as thin git bundles (`Archeto.Nodes.HomeBundles`),
  rebuilt from a fresh main repo, the forge and the bundle when the cache root is
  gone, and expired once the ticket has been closed for the grace period.

  Real git on fixture repos (`Archeto.Test.HomeBundleFixture`): a bare forge, a main
  repo cloned from it, the ticket's private clone, and a `Local` object store kept
  outside the cache root.
  """
  use Archeto.DataCase, async: false

  import Archeto.Test.HomeBundleFixture

  alias Archeto.Config.Paths
  alias Archeto.LifecycleFixtures
  alias Archeto.Nodes.HomeBundles
  alias Archeto.ObjectStore
  alias Archeto.Tasks.{Issue, Workspace}
  alias Archeto.Worker.{BranchNamer, PrivateClone, Worktree}

  @moduletag :tmp_dir
  @repo "hb/repo"
  @run "0193b1e2-0000-7000-8000-000000000001"

  setup %{tmp_dir: tmp} do
    %{forge: forge, main: main} = forge!(tmp)
    cache = Path.join(tmp, "cache")
    repo = main_repo!(forge, Path.join(cache, "repos/repo"))
    use_worktree_root!(Path.join(cache, "worktrees"))
    store = store(Path.join(tmp, "objects"))
    enable!(store)

    n = System.unique_integer([:positive])

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "hb-#{n}",
        prefix: "hb#{n}",
        config: %{"repo_paths" => %{@repo => %{"path" => repo, "url" => forge}}}
      })

    task = ticket!(ws, "mirror me")
    {branch, clone} = clone!(repo, task)

    %{
      forge: forge,
      main: main,
      cache: cache,
      repo: repo,
      store: store,
      ws: ws,
      task: task,
      branch: branch,
      clone: clone,
      tmp: tmp
    }
  end

  defp ticket!(ws, title) do
    {:ok, task} = Ash.create(Issue, %{title: title, workspace_id: ws.id})
    task
  end

  defp clone!(repo, task) do
    branch = BranchNamer.derive(task)

    {:ok, clone} =
      Worktree.create(repo, branch, "main", layout: :private_clone, seed_paths: false)

    {branch, clone}
  end

  defp mirror!(c, opts \\ []) do
    HomeBundles.mirror(
      Keyword.get(opts, :clone, c.clone),
      Keyword.merge([ticket: c.task.id, repo: @repo, run: @run, event: :ingest], opts)
    )
  end

  defp keys(prefix \\ "bundles/") do
    {:ok, entries} = ObjectStore.list(prefix, config: store_config())
    Enum.map(entries, & &1.key)
  end

  defp store_config, do: Application.fetch_env!(:archeto, :home_bundles)[:store][:config]

  defp download!(key, tmp) do
    {:ok, body} = ObjectStore.get(key, config: store_config())
    path = Path.join(tmp, "dl-#{System.unique_integer([:positive])}.bundle")
    File.write!(path, body)
    path
  end

  # The server dies and comes back on an empty cache root: the main repo and every
  # home clone are gone, and the main repo is cloned again from the forge.
  defp lose_cache_root!(c) do
    File.rm_rf!(c.cache)
    main_repo!(c.forge, c.repo)
  end

  defp rev(dir, ref), do: git!(dir, ["rev-parse", "--verify", "-q", ref])

  # The downloads of rebuilds that are on disk (each is removed once its rebuild ends).
  defp scratch_bundles do
    [Paths.scratch_root(), "home-bundles", "rehydrate-*.bundle"]
    |> Path.join()
    |> Path.wildcard()
    |> Enum.sort()
  end

  # Unset an OS env var for the rest of the test, restoring it on exit.
  defp unset_env!(name) do
    prior = System.get_env(name)
    System.delete_env(name)
    on_exit(fn -> if prior, do: System.put_env(name, prior) end)
  end

  describe "enabled?/1 under the :auto default" do
    setup c do
      enable!(c.store, enabled: :auto)

      for prefix <- ~w(ARCHETO_ WARDMAST_ ARB_ ARBITER_),
          name <- ~w(HOME_BUNDLES OBJECT_STORE),
          do: unset_env!(prefix <> name)

      :ok
    end

    test "is on with the S3 object store and off with the Local default" do
      refute HomeBundles.enabled?()

      put_system_env("WARDMAST_OBJECT_STORE", "s3")
      assert HomeBundles.enabled?()

      put_system_env("WARDMAST_OBJECT_STORE", "local")
      refute HomeBundles.enabled?()
    end

    test "WARDMAST_HOME_BUNDLES forces it either way" do
      put_system_env("WARDMAST_HOME_BUNDLES", "on")
      assert HomeBundles.enabled?()

      put_system_env("WARDMAST_OBJECT_STORE", "s3")
      put_system_env("WARDMAST_HOME_BUNDLES", "off")
      refute HomeBundles.enabled?()

      put_system_env("WARDMAST_HOME_BUNDLES", " On ")
      assert HomeBundles.enabled?()
    end

    test "an explicit setting or option wins over the environment", c do
      put_system_env("WARDMAST_OBJECT_STORE", "s3")
      refute HomeBundles.enabled?(enabled: false)

      enable!(c.store, enabled: false)
      refute HomeBundles.enabled?()

      put_system_env("WARDMAST_HOME_BUNDLES", "off")
      assert HomeBundles.enabled?(enabled: true)
    end
  end

  describe "mirror/2" do
    test "writes a thin bundle of the branch and the run's checkpoint, and a manifest naming them",
         c do
      work = node_work!(c.clone, @run)

      assert {:ok, manifest} = mirror!(c)

      branch_ref = "refs/heads/" <> c.branch
      checkpoint_ref = "refs/arbiter/checkpoint/" <> @run

      assert manifest.refs == %{branch_ref => work.tip, checkpoint_ref => work.checkpoint}
      assert manifest.basis == %{"refs/remotes/origin/main" => c.main}
      assert manifest.branch == c.branch
      assert manifest.base == "main"
      assert manifest.ticket == c.task.id
      assert manifest.event == "ingest"

      prefix = HomeBundles.run_prefix(@repo, c.task.id, @run)
      assert prefix == "bundles/hb%2Frepo/#{c.task.id}/#{@run}/"
      assert Enum.sort(keys()) == Enum.sort([prefix <> "manifest.json", manifest.bundle])

      bundle = download!(manifest.bundle, c.tmp)
      heads = git!(c.repo, ["bundle", "list-heads", bundle])
      assert heads =~ "#{work.tip} #{branch_ref}"
      assert heads =~ "#{work.checkpoint} #{checkpoint_ref}"

      # Thin: based on the forge head, and carrying only what the forge lacks.
      shape = bundle_shape(bundle)
      assert shape.prerequisites == [c.main]
      forge_objects = object_count(c.clone, [c.main])
      all_objects = object_count(c.clone, [work.tip, work.checkpoint])
      assert forge_objects >= 9
      assert shape.objects == all_objects - forge_objects
      assert shape.objects == object_count(c.clone, [work.tip, work.checkpoint, "^" <> c.main])
    end

    test "a branch already on the forge is part of the basis: only the checkpoint travels", c do
      File.write!(Path.join(c.clone, "lib/pushed.ex"), "pushed\n")
      git!(c.clone, ["add", "lib/pushed.ex"])
      git!(c.clone, ["commit", "-q", "-m", "pushed commit"], author_env())
      git!(c.clone, ["push", "-q", "origin", c.branch])
      pushed = rev(c.clone, "HEAD")
      assert rev(c.clone, "refs/remotes/origin/" <> c.branch) == pushed

      File.write!(Path.join(c.clone, "lib/pushed.ex"), "pushed, then edited\n")
      index = Path.join(c.tmp, "ckpt-index")
      git!(c.clone, ["read-tree", pushed], [{"GIT_INDEX_FILE", index}])
      git!(c.clone, ["add", "lib/pushed.ex"], [{"GIT_INDEX_FILE", index}])
      tree = git!(c.clone, ["write-tree"], [{"GIT_INDEX_FILE", index}])
      ckpt = git!(c.clone, ["commit-tree", "-p", pushed, "-m", "snap", tree], author_env())
      git!(c.clone, ["update-ref", "refs/arbiter/checkpoint/" <> @run, ckpt])

      assert {:ok, manifest} = mirror!(c)

      assert manifest.basis == %{
               "refs/remotes/origin/main" => c.main,
               ("refs/remotes/origin/" <> c.branch) => pushed
             }

      shape = bundle_shape(download!(manifest.bundle, c.tmp))
      assert shape.prerequisites == [pushed]
      # the snapshot commit, its tree and lib/ tree, and the edited blob
      assert shape.objects == object_count(c.clone, [ckpt, "^" <> pushed])
    end

    test "nothing the forge lacks: the manifest records the refs and no bundle is written", c do
      assert {:ok, manifest} = mirror!(c)

      assert manifest.bundle == nil
      assert manifest.refs == %{("refs/heads/" <> c.branch) => c.main}
      assert keys() == [HomeBundles.run_prefix(@repo, c.task.id, @run) <> "manifest.json"]
    end

    test "a later mirror of the run replaces its bundle", c do
      node_work!(c.clone, @run)
      assert {:ok, first} = mirror!(c)

      File.write!(Path.join(c.clone, "lib/second.ex"), "second\n")
      git!(c.clone, ["add", "lib/second.ex"])
      git!(c.clone, ["commit", "-q", "-m", "second"], author_env())
      second_tip = rev(c.clone, "HEAD")

      assert {:ok, second} = mirror!(c, event: :sync_back)
      assert second.refs["refs/heads/" <> c.branch] == second_tip
      assert second.bundle != first.bundle
      assert second.event == "sync_back"

      prefix = HomeBundles.run_prefix(@repo, c.task.id, @run)
      assert Enum.sort(keys()) == Enum.sort([prefix <> "manifest.json", second.bundle])
      assert {:ok, ^second} = HomeBundles.latest(@repo, c.task.id)
    end

    test "disabled, it writes nothing", c do
      node_work!(c.clone, @run)
      assert {:ok, :disabled} = mirror!(c, enabled: false)
      assert keys() == []
    end

    test "a directory that is not a git checkout is refused, and nothing is written", c do
      not_a_repo = Path.join(c.tmp, "plain")
      File.mkdir_p!(not_a_repo)
      assert {:error, _} = mirror!(c, clone: not_a_repo, branch: "x", base: "main")
      assert keys() == []
    end

    test "every mirror is reported as a [:archeto, :home_bundles, :mirror] event", c do
      attach_mirror_events!()
      work = node_work!(c.clone, @run)
      assert {:ok, manifest} = mirror!(c)
      ticket = c.task.id

      assert_receive {:home_bundles_mirror, %{bundle_bytes: bytes, duration: duration},
                      %{ticket: ^ticket, repo: @repo, run: @run, event: :ingest, result: :ok}}

      assert bytes == manifest.bundle_bytes and bytes > 0
      assert is_integer(duration)
      assert manifest.refs["refs/heads/" <> c.branch] == work.tip

      not_a_repo = Path.join(c.tmp, "plain")
      File.mkdir_p!(not_a_repo)
      assert {:error, reason} = mirror!(c, clone: not_a_repo, branch: "x", base: "main")

      assert_receive {:home_bundles_mirror, %{bundle_bytes: 0},
                      %{ticket: ^ticket, result: {:error, ^reason}}}

      assert {:ok, :disabled} = mirror!(c, enabled: false)
      refute_receive {:home_bundles_mirror, _, _}
    end
  end

  describe "mirror_async/2 and mirror_after_sync/4 (after a sync-back)" do
    test "mirror_async/2 mirrors in a task of its own, which it returns", c do
      node_work!(c.clone, @run)

      assert {:ok, pid} =
               HomeBundles.mirror_async(c.clone,
                 ticket: c.task.id,
                 repo: @repo,
                 run: @run,
                 event: :sync_back
               )

      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 10_000
      assert {:ok, %{event: "sync_back", run: @run}} = HomeBundles.latest(@repo, c.task.id)
    end

    test "mirror_after_sync/4 mirrors under the base ticket, the run or `sync-back`", c do
      work = node_work!(c.clone, @run)

      assert {:ok, pid} =
               HomeBundles.mirror_after_sync(c.clone, c.task.id <> "#review#impl1", @repo, nil)

      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 10_000

      assert {:ok, manifest} = HomeBundles.latest(@repo, c.task.id)
      assert manifest.ticket == c.task.id
      assert manifest.run == "sync-back"
      assert manifest.event == "sync_back"
      assert manifest.refs == %{("refs/heads/" <> c.branch) => work.tip}

      assert {:ok, pid} = HomeBundles.mirror_after_sync(c.clone, c.task.id, @repo, @run)
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 10_000
      assert {:ok, %{run: @run, refs: refs}} = HomeBundles.latest(@repo, c.task.id)
      assert refs["refs/arbiter/checkpoint/" <> @run] == work.checkpoint
    end

    test "mirror_after_sync/4 ignores what has no owner, no clone, or mirroring off", c do
      plain = Path.join(c.tmp, "plain")
      File.mkdir_p!(plain)

      assert :ignored = HomeBundles.mirror_after_sync(c.clone, c.task.id, "unknown", @run)
      assert :ignored = HomeBundles.mirror_after_sync(c.clone, nil, @repo, @run)
      assert :ignored = HomeBundles.mirror_after_sync(nil, c.task.id, @repo, @run)
      assert :ignored = HomeBundles.mirror_after_sync(plain, c.task.id, @repo, @run)

      enable!(c.store, enabled: false)
      assert :ignored = HomeBundles.mirror_after_sync(c.clone, c.task.id, @repo, @run)
      assert keys() == []
    end
  end

  describe "rehydrate/2" do
    test "rebuilds a lost clone from the fresh main repo and the bundle, checkpoint re-applied",
         c do
      work = node_work!(c.clone, @run)
      expected = modes(c.clone)
      {:ok, _} = mirror!(c)

      lose_cache_root!(c)
      refute File.exists?(c.clone)

      assert {:ok, path} = HomeBundles.rehydrate(c.task, repo: @repo, repo_path: c.repo)
      assert path == c.clone
      assert PrivateClone.clone?(path)
      assert PrivateClone.branch(path) == c.branch

      assert rev(path, "HEAD") == work.tip
      assert rev(path, "refs/heads/" <> c.branch) == work.tip
      assert rev(path, "refs/arbiter/checkpoint/" <> @run) == work.checkpoint
      assert rev(path, "refs/remotes/origin/main") == c.main

      # the uncommitted work reads as uncommitted again
      assert File.read!(Path.join(path, "README.md")) =~ "edited, uncommitted"
      assert File.read!(Path.join(path, "lib/untracked.ex")) == "untracked work\n"
      status = git!(path, ["status", "--porcelain"])
      assert status =~ " M README.md"
      assert status =~ "?? lib/untracked.ex"
      assert modes(path) == expected

      # the branch is back in the main repo too, where a sync-back would have put it
      assert rev(c.repo, "refs/heads/" <> c.branch) == work.tip
      assert :ok = PrivateClone.verify(path)
    end

    test "a branch pushed after the last mirror: the forge's newer head wins", c do
      work = node_work!(c.clone, @run)
      {:ok, _} = mirror!(c)

      # Someone (the merge queue, a fix round) pushed a descendant after the mirror.
      other = Path.join(c.tmp, "other")
      git!(c.tmp, ["clone", "-q", c.forge, other])
      git!(other, ["fetch", "-q", c.clone, "refs/heads/#{c.branch}:refs/heads/#{c.branch}"])
      git!(other, ["checkout", "-q", c.branch])
      File.write!(Path.join(other, "lib/later.ex"), "later\n")
      git!(other, ["add", "lib/later.ex"])
      git!(other, ["commit", "-q", "-m", "later"], author_env())
      git!(other, ["push", "-q", "origin", c.branch])
      later = rev(other, "HEAD")

      lose_cache_root!(c)

      assert {:ok, path} = HomeBundles.rehydrate(c.task, repo: @repo, repo_path: c.repo)
      assert rev(path, "HEAD") == later
      assert rev(path, "refs/remotes/origin/" <> c.branch) == later
      # the checkpoint is kept, but not re-applied over a head it was not taken on
      assert rev(path, "refs/arbiter/checkpoint/" <> @run) == work.checkpoint
      assert git!(path, ["status", "--porcelain"]) == ""
    end

    test "with no bundle for the ticket there is nothing to rebuild", c do
      lose_cache_root!(c)

      assert {:error, :no_bundle} =
               HomeBundles.rehydrate(c.task, repo: @repo, repo_path: c.repo)

      refute File.exists?(c.clone)
    end

    test "a bundle that is not the one the manifest names is refused, and not kept", c do
      node_work!(c.clone, @run)
      {:ok, manifest} = mirror!(c)
      :ok = ObjectStore.put(manifest.bundle, "not the mirrored bundle", config: c.store)
      lose_cache_root!(c)
      scratch = scratch_bundles()

      assert {:error, {:bundle_digest_mismatch, key}} =
               HomeBundles.rehydrate(c.task, repo: @repo, repo_path: c.repo)

      assert key == manifest.bundle
      refute File.exists?(c.clone)
      assert scratch_bundles() == scratch
    end

    test "a download cut short is refused, and what it wrote is removed", c do
      node_work!(c.clone, @run)
      {:ok, manifest} = mirror!(c)
      # Listed and sized, so the download starts, but reading it then fails.
      object = Path.join(c.store.local_root, manifest.bundle)
      File.chmod!(object, 0o000)
      on_exit(fn -> File.chmod(object, 0o600) end)
      lose_cache_root!(c)
      scratch = scratch_bundles()

      assert {:error, {:store, {:download_failed, _}}} =
               HomeBundles.rehydrate(c.task, repo: @repo, repo_path: c.repo)

      refute File.exists?(c.clone)
      assert scratch_bundles() == scratch
    end

    test "a clone that is already there is returned untouched", c do
      node_work!(c.clone, @run)
      {:ok, _} = mirror!(c)
      File.write!(Path.join(c.clone, "local-only.txt"), "still here\n")

      assert {:ok, path} = HomeBundles.rehydrate(c.task, repo: @repo, repo_path: c.repo)
      assert path == c.clone
      assert File.read!(Path.join(path, "local-only.txt")) == "still here\n"
    end
  end

  describe "rehydrate_all/1 (the boot step)" do
    test "rebuilds every open ticket's lost clone; a closed ticket's is left alone", c do
      work = node_work!(c.clone, @run)
      {:ok, _} = mirror!(c)

      closed = ticket!(c.ws, "closed one")
      {_branch, closed_clone} = clone!(c.repo, closed)
      node_work!(closed_clone, @run)
      {:ok, _} = mirror!(c, clone: closed_clone, ticket: closed.id)
      LifecycleFixtures.put_state!(closed, :closed)

      lose_cache_root!(c)

      assert {:ok, report} = HomeBundles.rehydrate_all(primary?: true)
      assert report == %{c.task.id => :rehydrated}
      assert rev(c.clone, "HEAD") == work.tip
      refute File.exists?(closed_clone)

      # a second boot finds the clone in place
      assert {:ok, %{} = again} = HomeBundles.rehydrate_all(primary?: true)
      assert again == %{c.task.id => :present}
    end

    test "is skipped on a non-primary instance and when mirroring is off", c do
      node_work!(c.clone, @run)
      {:ok, _} = mirror!(c)
      lose_cache_root!(c)

      assert {:ok, :skipped} = HomeBundles.rehydrate_all(primary?: false)
      assert {:ok, :skipped} = HomeBundles.rehydrate_all(primary?: true, enabled: false)
      refute File.exists?(c.clone)
    end
  end

  describe "expire/1" do
    test "drops a ticket's bundles once it has been closed for the grace period", c do
      node_work!(c.clone, @run)
      {:ok, _} = mirror!(c)

      open = ticket!(c.ws, "still open")
      {_b, open_clone} = clone!(c.repo, open)
      node_work!(open_clone, @run)
      {:ok, _} = mirror!(c, clone: open_clone, ticket: open.id)

      closed = LifecycleFixtures.put_state!(c.task, :closed)
      closed_at = Ash.get!(Issue, closed.id).closed_at
      hour = 3_600_000

      # inside the grace period: kept
      assert {:ok, []} =
               HomeBundles.expire(grace_ms: hour, now: DateTime.add(closed_at, 30, :minute))

      assert keys(HomeBundles.ticket_prefix(@repo, c.task.id)) != []

      # past it: gone, and the open ticket's are untouched
      assert {:ok, [expired]} =
               HomeBundles.expire(grace_ms: hour, now: DateTime.add(closed_at, 2, :hour))

      assert expired == c.task.id
      assert keys(HomeBundles.ticket_prefix(@repo, c.task.id)) == []
      assert keys(HomeBundles.ticket_prefix(@repo, open.id)) != []
    end

    test "a ticket that no longer exists has its bundles dropped", c do
      node_work!(c.clone, @run)
      {:ok, _} = mirror!(c, ticket: "bd-gone00")

      assert {:ok, ["bd-gone00"]} = HomeBundles.expire(grace_ms: 0)
      assert keys() == []
    end
  end

  # What a directory looks like, `.git` excluded: `%{path => {:file, content} | {:symlink, t}}`.
  defp modes(dir) do
    for path <- Path.wildcard(Path.join(dir, "**/*"), match_dot: true),
        not String.contains?(path, "/.git/"),
        not String.ends_with?(path, "/.git"),
        {:ok, st} <- [File.lstat(path)],
        st.type != :directory,
        into: %{} do
      rel = Path.relative_to(path, dir)

      case st.type do
        :symlink -> {rel, {:symlink, File.read_link!(path)}}
        _ -> {rel, {:file, File.read!(path)}}
      end
    end
  end
end
