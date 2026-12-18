defmodule Archeto.Nodes.RecoveryContextTest do
  @moduledoc "RW12: the checkout context a run's recovery is authorized against."
  use Archeto.DataCase, async: false

  alias Archeto.Nodes.{HomeBundles, Recovery}
  alias Archeto.Tasks.{Issue, Workspace}
  alias Archeto.Test.HomeBundleFixture
  alias Archeto.Worker.{BranchNamer, Worktree}
  alias Archeto.Workers.Run

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    repo = Path.join(tmp, "repo")
    File.mkdir_p!(repo)
    {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", repo])
    {_, 0} = System.cmd("git", ["-C", repo, "config", "user.email", "t@e.com"])
    {_, 0} = System.cmd("git", ["-C", repo, "config", "user.name", "T"])
    {_, 0} = System.cmd("git", ["-C", repo, "config", "commit.gpgsign", "false"])
    File.write!(Path.join(repo, "README.md"), "x\n")
    {_, 0} = System.cmd("git", ["-C", repo, "add", "README.md"])
    {_, 0} = System.cmd("git", ["-C", repo, "commit", "-q", "-m", "i"])
    remote = Path.join(tmp, "remote.git")
    {_, 0} = System.cmd("git", ["init", "-q", "--bare", "-b", "main", remote])
    {_, 0} = System.cmd("git", ["-C", repo, "remote", "add", "origin", remote])
    {_, 0} = System.cmd("git", ["-C", repo, "push", "-q", "origin", "main"])

    previous = Application.fetch_env(:archeto, :worktree_root)
    Application.put_env(:archeto, :worktree_root, Path.join(tmp, "wt"))

    on_exit(fn ->
      case previous do
        {:ok, v} -> Application.put_env(:archeto, :worktree_root, v)
        :error -> Application.delete_env(:archeto, :worktree_root)
      end
    end)

    {:ok, ws} = Ash.create(Workspace, %{name: "rec-ctx-ws", prefix: "rc"})
    {:ok, task} = Ash.create(Issue, %{title: "recover me", workspace_id: ws.id})
    %{repo: repo, task: task, ws: ws}
  end

  defp run_for(task, ws, config_dir) do
    Ash.create!(Run, %{
      task_id: task.id,
      base_task_id: task.id,
      repo: "trib/repo",
      workspace_id: ws.id,
      kind: :implement,
      provider: "claude",
      state: :working,
      config_dir: config_dir,
      started_at: DateTime.utc_now()
    })
  end

  test "is the ticket's preserved private clone: path, branch, base and config dir",
       %{repo: repo, task: task, ws: ws} do
    branch = BranchNamer.derive(task)
    {:ok, clone} = Worktree.create(repo, branch, "main", layout: :private_clone)
    run = run_for(task, ws, "/cfg/dir")

    assert {:ok, ctx} = Recovery.context(run)
    assert ctx.home == clone
    assert ctx.branch == branch
    assert ctx.base == "main"
    assert ctx.config_dir == "/cfg/dir"
    assert is_list(ctx.seeded_paths)
    # K8S-12: who the ingest mirrors the clone under.
    assert ctx.ticket == task.id
    assert ctx.repo == "trib/repo"
  end

  test "no home clone, no context: the run is not asked for", %{task: task, ws: ws} do
    assert {:error, :no_home_clone} = Recovery.context(run_for(task, ws, nil))
  end

  test "a ReviewGate review or fix-round run resolves to the base ticket's clone",
       %{repo: repo, task: task, ws: ws} do
    branch = BranchNamer.derive(task)
    {:ok, clone} = Worktree.create(repo, branch, "main", layout: :private_clone)

    for synthetic <- [task.id <> "#review", task.id <> "#review#impl1"] do
      run = %{run_for(task, ws, "/cfg/dir") | task_id: synthetic}
      assert {:ok, ctx} = Recovery.context(run)
      assert ctx.home == clone
      assert ctx.branch == branch
      assert ctx.ticket == task.id
    end
  end

  test "a run whose ticket is gone has no context", %{task: task, ws: ws} do
    run = run_for(task, ws, nil)
    assert {:error, _} = Recovery.context(%{run | task_id: "bd-nope"})
  end

  # K8S-12: the server came back on an empty cache root. The clone is rebuilt from the
  # bundle the last ingest mirrored, so the node's retained work has somewhere to go.
  describe "a home clone the cache root lost" do
    setup %{tmp_dir: tmp} do
      %{forge: forge} = HomeBundleFixture.forge!(Path.join(tmp, "hb"))
      cache = Path.join(tmp, "cache")
      repo = HomeBundleFixture.main_repo!(forge, Path.join(cache, "repos/repo"))
      HomeBundleFixture.use_worktree_root!(Path.join(cache, "worktrees"))
      HomeBundleFixture.enable!(HomeBundleFixture.store(Path.join(tmp, "objects")))

      {:ok, ws} =
        Ash.create(Workspace, %{
          name: "rec-ctx-hb",
          prefix: "rh",
          config: %{"repo_paths" => %{"trib/repo" => %{"path" => repo, "url" => forge}}}
        })

      {:ok, task} = Ash.create(Issue, %{title: "rebuild me", workspace_id: ws.id})
      branch = BranchNamer.derive(task)

      {:ok, clone} =
        Worktree.create(repo, branch, "main", layout: :private_clone, seed_paths: false)

      %{forge: forge, cache: cache, main: repo, task: task, ws: ws, branch: branch, clone: clone}
    end

    defp lose_cache_root!(c) do
      File.rm_rf!(c.cache)
      HomeBundleFixture.main_repo!(c.forge, c.main)
    end

    test "is rebuilt from its mirror, branch and checkpoint, not refused", c do
      run = run_for(c.task, c.ws, "/cfg/dir")
      work = HomeBundleFixture.node_work!(c.clone, run.id)

      assert {:ok, %{bundle: bundle}} =
               HomeBundles.mirror(c.clone,
                 ticket: c.task.id,
                 repo: "trib/repo",
                 run: run.id,
                 event: :ingest
               )

      assert is_binary(bundle)
      lose_cache_root!(c)
      refute File.exists?(c.clone)

      assert {:ok, ctx} = Recovery.context(run)
      assert ctx.home == c.clone
      assert ctx.branch == c.branch
      assert ctx.ticket == c.task.id
      assert HomeBundleFixture.git!(c.clone, ["rev-parse", "HEAD"]) == work.tip

      assert HomeBundleFixture.git!(c.clone, ["rev-parse", "refs/arbiter/checkpoint/#{run.id}"]) ==
               work.checkpoint
    end

    # The boot step's per-ticket timeout killed the rebuild after it attached the clone:
    # a private clone on its branch, without the run's work, and the rebuild's marker.
    defp mirrored_then_half_built!(c) do
      run = run_for(c.task, c.ws, "/cfg/dir")
      work = HomeBundleFixture.node_work!(c.clone, run.id)

      {:ok, _} =
        HomeBundles.mirror(c.clone,
          ticket: c.task.id,
          repo: "trib/repo",
          run: run.id,
          event: :ingest
        )

      lose_cache_root!(c)
      %{marker: marker} = HomeBundleFixture.half_built!(c.main, c.branch, base: "main")
      refute File.exists?(Path.join(c.clone, "lib/untracked.ex"))
      %{run: run, work: work, marker: marker}
    end

    test "a clone a killed rebuild left half built (its marker still there) is rebuilt, not taken",
         c do
      %{run: run, work: work, marker: marker} = mirrored_then_half_built!(c)

      assert {:ok, ctx} = Recovery.context(run)
      assert ctx.home == c.clone
      refute File.exists?(marker)
      assert HomeBundleFixture.git!(c.clone, ["rev-parse", "HEAD"]) == work.tip

      assert HomeBundleFixture.git!(c.clone, ["rev-parse", "refs/arbiter/checkpoint/#{run.id}"]) ==
               work.checkpoint

      assert File.read!(Path.join(c.clone, "lib/untracked.ex")) == "untracked work\n"
    end

    test "with mirroring off, a clone with a marker is taken as it is: nothing could rebuild it",
         c do
      %{run: run, marker: marker} = mirrored_then_half_built!(c)

      HomeBundleFixture.enable!(HomeBundleFixture.store(Path.join(c.tmp_dir, "objects")),
        enabled: false
      )

      assert {:ok, ctx} = Recovery.context(run)
      assert ctx.home == c.clone
      assert File.exists?(marker)
      refute File.exists?(Path.join(c.clone, "lib/untracked.ex"))
    end

    test "with nothing mirrored there is still no home clone", c do
      run = run_for(c.task, c.ws, nil)
      lose_cache_root!(c)

      assert {:error, :no_home_clone} = Recovery.context(run)
    end
  end
end
