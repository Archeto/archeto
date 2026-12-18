defmodule Archeto.Nodes.HomeBundlesFaultInjectionTest do
  @moduledoc """
  K8S-12 acceptance (design bd-1ox9yn §5.2-5.3): the server is killed between a node's
  ingest and any push, and comes back on an **empty cache root** (the main repo and
  every home clone gone). The boot sweep rebuilds the ticket's home clone from the
  bundle the ingest mirrored, before the resume gate opens, and the resume succeeds.

  Everything is real but the agent: a ticket dispatched on a podman workspace (a
  private clone) against a repo with an origin (`Archeto.Test.ResumeSlotFixture`), the
  node half of the checkout sync (`Archeto.NodeAgent.Checkout`), the primary's ingest
  (`Archeto.Nodes.Checkout.ingest/2`), the main repo cloned again by
  `Archeto.Repos.Provisioner.ensure_clone/2`, the boot sweep
  (`Archeto.Boot.ReconcileSweep`, with node recovery and the reconcilers stubbed), and
  `Dispatch.resume/2`.
  """
  use Archeto.DataCase, async: false

  import Archeto.Test.HomeBundleFixture

  alias Archeto.Boot.{ReconcileSweep, ResumeGate}
  alias Archeto.NodeAgent.Checkout, as: Shadow
  alias Archeto.Nodes.{Checkout, HomeBundles}
  alias Archeto.Repos.Provisioner
  alias Archeto.Tasks.{Issue, Workspace}
  alias Archeto.Test.{ResumeSlotFixture, StubResumeDeferrer}
  alias Archeto.Worker
  alias Archeto.Worker.{BranchNamer, Dispatch, PrivateClone, Worktree}
  alias Archeto.Workers.Run

  require Ash.Query

  @moduletag :tmp_dir
  @repo ResumeSlotFixture.repo()
  @podman [security: %{"sandbox" => %{"backend" => "podman"}}]

  defmodule CloneWatchingReconciler do
    @moduledoc false
    # The boot sweep's reconcile steps, inert, except that the resume step reports
    # whether the watched home clone is on disk and whether the gate is still closed.
    def sweep_worker_process_groups(_), do: {:ok, 0}
    def reconcile_orphaned_runs(_), do: {:ok, 0}
    def reconcile_shutdown_casualties(_), do: {:ok, 0}
    def sweep_worker_scopes(_), do: {:ok, 0}
    def reconcile_ci_waits(_), do: {:ok, 0}
    def reconcile_review_passes(_), do: {:ok, 0}
    def reconcile_held_resumes(_), do: {:ok, 0}
    def restarted_ids(_), do: []
    def reconcile_open_pr_tasks(_), do: {:ok, 0}

    def reconcile_resumable_tasks(_) do
      %{test: test, clone: clone} = Application.fetch_env!(:archeto, :fault_injection_watch)
      send(test, {:sweep_step, :resume, PrivateClone.clone?(clone), ResumeGate.open?()})
      {:ok, 0}
    end
  end

  setup %{tmp_dir: tmp} do
    sandbox = ResumeSlotFixture.setup_repo!()
    StubResumeDeferrer.reset()

    for {key, value} <- [
          worker_container_available: true,
          worker_container_network_available: true,
          worker_deps_cache: false
        ],
        do: put_app_env(:archeto, key, value)

    on_exit(fn -> ResumeGate.open() end)
    enable!(store(Path.join(tmp, "objects")))
    %{sandbox: sandbox, tmp: tmp}
  end

  defp parked!(title) do
    n = System.unique_integer([:positive])

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "fault-injection-#{n}",
        prefix: "fi#{n}",
        config: %{"worker" => %{"placement" => "prefer_remote"}}
      })

    {:ok, task} = Ash.create(Issue, %{title: title, workspace_id: ws.id})

    {:ok, first} =
      Dispatch.dispatch(
        task.id,
        [
          force: true,
          repo: @repo,
          start_driver: false,
          publish: Archeto.DispatchImageStub.publish(),
          plan: Archeto.DispatchImageStub.plan(),
          nodes: [row("n-first")]
        ] ++ @podman
      )

    :ok = Worker.fail(first.worker_pid, :review_gate_rejected)
    clone = Worktree.worktree_path(BranchNamer.derive(task))
    assert PrivateClone.clone?(clone)
    %{task: task, first: first, clone: clone, run: latest_run_id(task.id)}
  end

  defp latest_run_id(task_id) do
    Run
    |> Ash.Query.filter(task_id == ^task_id)
    |> Ash.Query.sort(started_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read!()
    |> hd()
    |> Map.fetch!(:id)
  end

  defp row(id) do
    %{
      id: id,
      name: "fault-node",
      state: :online,
      health: :ready,
      max: 2,
      live: 0,
      workspace_ids: [],
      labels: [],
      caps: %{"image" => "registry"}
    }
  end

  defp resume_opts do
    test = self()

    [
      start_driver: false,
      claude_start: fn session_opts ->
        send(test, {:spawned, Keyword.get(session_opts, :node)})
        {:ok, :captured}
      end,
      publish: Archeto.DispatchImageStub.publish(),
      plan: Archeto.DispatchImageStub.plan(),
      nodes: [row("n-resume")]
    ] ++ @podman
  end

  defp rev(dir, ref), do: git!(dir, ["rev-parse", "--verify", "-q", ref])

  # The node's side of the run: seeded from the home clone, it commits on the branch,
  # leaves an edit and a new file uncommitted, and packages the snapshot for upload.
  defp node_run!(c, clone, run, branch) do
    seed = Path.join(c.tmp, "seed.bundle")
    {:ok, _} = Checkout.seed_bundle(clone, run: run, branch: branch, base: "main", dest: seed)
    shadow = Path.join(c.tmp, "node/shadow")

    {:ok, info} =
      Shadow.seed(%{
        store: Path.join(c.tmp, "node/store.git"),
        shadow: shadow,
        bundle: seed,
        run: run,
        branch: branch,
        base: "main"
      })

    File.mkdir_p!(Path.join(shadow, "lib"))
    File.write!(Path.join(shadow, "lib/node_commit.ex"), "committed on the node\n")
    git!(shadow, ["add", "lib/node_commit.ex"])
    git!(shadow, ["commit", "-q", "-m", "node commit"], author_env())
    File.write!(Path.join(shadow, "README.md"), "edited on the node\n")
    File.write!(Path.join(shadow, "lib/node_untracked.ex"), "uncommitted on the node\n")

    dest = Path.join(c.tmp, "up.bundle")

    {:ok, up} =
      Shadow.package(%{shadow: shadow, run: run, branch: branch, known: info.known, dest: dest})

    up.path
  end

  defp on_forge?(origin, sha) do
    {_, code} =
      System.cmd("git", ["--git-dir", origin, "cat-file", "-e", sha <> "^{commit}"],
        stderr_to_stdout: true
      )

    code == 0
  end

  test "killed between ingest and push, back on an empty cache root: rebuilt, then resumed",
       c do
    %{task: task, first: first, clone: clone, run: run} = parked!("crash before the push")
    branch = BranchNamer.derive(task)
    upload = node_run!(c, clone, run, branch)

    # The primary ingests the node's work into the home clone, which mirrors it.
    scratch = Path.join(c.tmp, "scratch")
    File.mkdir_p!(scratch)

    ctx = %{
      home: clone,
      branch: branch,
      base: "main",
      seeded_paths: [],
      run: run,
      scratch: scratch,
      ticket: task.id,
      repo: @repo
    }

    assert {:ok, %{head: head, snapshot: snapshot}} = Checkout.ingest(upload, ctx)
    assert is_binary(snapshot)
    assert {:ok, %{event: "ingest", refs: refs}} = HomeBundles.latest(@repo, task.id)
    assert refs["refs/heads/" <> branch] == head

    # Nothing was pushed: the forge has never seen the node's commit.
    refute on_forge?(c.sandbox.origin, head)

    # The server is killed here...
    ref = Process.monitor(first.worker_pid)
    Process.exit(first.worker_pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}, 5_000

    # ...and comes back on an empty cache root: the Provisioner clones the main repo
    # again from the forge, and no home clone is left.
    File.rm_rf!(c.sandbox.repo)
    File.rm_rf!(c.sandbox.worktree_root)
    refute File.exists?(clone)

    assert {:ok, :cloned} =
             Provisioner.ensure_clone(%{
               name: @repo,
               path: c.sandbox.repo,
               url: c.sandbox.origin,
               workspace: nil
             })

    # The boot sweep rebuilds the clone first: recovery and the resume step find it,
    # and the gate is still closed when they run.
    put_app_env(:archeto, :fault_injection_watch, %{test: self(), clone: clone})
    test = self()

    recovery = fn _opts ->
      send(test, {:sweep_step, :recovery, PrivateClone.clone?(clone), ResumeGate.open?()})
      {:ok, %{}}
    end

    ResumeGate.close()
    ReconcileSweep.run(primary?: true, recovery: recovery, reconciler: CloneWatchingReconciler)

    assert_received {:sweep_step, :recovery, true, false}
    assert_received {:sweep_step, :resume, true, false}
    assert ResumeGate.open?()

    # The branch, the checkpoint and the uncommitted work are back.
    assert PrivateClone.clone?(clone)
    assert rev(clone, "refs/heads/" <> branch) == head
    assert rev(clone, "HEAD") == head
    assert rev(clone, "refs/arbiter/checkpoint/" <> run) == snapshot
    assert File.read!(Path.join(clone, "lib/node_commit.ex")) == "committed on the node\n"
    assert File.read!(Path.join(clone, "lib/node_untracked.ex")) == "uncommitted on the node\n"
    assert File.read!(Path.join(clone, "README.md")) == "edited on the node\n"
    assert git!(clone, ["status", "--porcelain"]) =~ " M README.md"

    # Still not on the forge: the rebuild pushed nothing.
    refute on_forge?(c.sandbox.origin, head)

    # And the ticket resumes from it.
    assert {:ok, %{worker_pid: pid}} = Dispatch.resume(task.id, resume_opts())
    assert pid != first.worker_pid
    assert_receive {:spawned, _node}, 5_000
    assert rev(clone, "refs/heads/" <> branch) == head
  end
end
