defmodule Archeto.Worker.DispatchResumeRehydrateTest do
  @moduledoc """
  K8S-12 (design bd-1ox9yn §5.3): a resume whose home clone is gone rebuilds it from
  the object store (`Archeto.Nodes.HomeBundles`) instead of refusing with
  `:no_outpost`, as long as the ticket's clone was mirrored. A clone a rebuild left
  half built (its marker still in the main repo) is rebuilt too, not resumed in.
  With nothing mirrored, or with mirroring off (a host install on the `Local`
  store), it behaves as before.

  Driven through the real `Dispatch.resume/2` against a real repo with an origin
  (`Archeto.Test.ResumeSlotFixture`): the ticket was dispatched on a podman workspace
  (a private clone), its run placed on a node, and its worker parked. The node's work
  is in the clone and mirrored, as an ingest leaves it; then the clone is deleted.
  """
  use Archeto.DataCase, async: false

  import Archeto.Test.HomeBundleFixture

  alias Archeto.Nodes.HomeBundles
  alias Archeto.Tasks.{Issue, Workspace}
  alias Archeto.Test.{ResumeSlotFixture, StubResumeDeferrer}
  alias Archeto.Worker
  alias Archeto.Worker.{BranchNamer, Dispatch, PrivateClone, Worktree}
  alias Archeto.Workers.Run

  require Ash.Query

  @moduletag :tmp_dir
  @repo ResumeSlotFixture.repo()
  @podman [security: %{"sandbox" => %{"backend" => "podman"}}]

  setup %{tmp_dir: tmp} do
    sandbox = ResumeSlotFixture.setup_repo!()
    StubResumeDeferrer.reset()

    for {key, value} <- [
          worker_container_available: true,
          worker_container_network_available: true,
          worker_deps_cache: false
        ],
        do: put_app_env(:archeto, key, value)

    store = store(Path.join(tmp, "objects"))
    %{sandbox: sandbox, store: store, tmp: tmp}
  end

  defp parked!(title) do
    n = System.unique_integer([:positive])

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "resume-rehydrate-#{n}",
        prefix: "rr#{n}",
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
      name: "rehydrate-node",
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

  test "a resume rebuilds a deleted home clone from its mirror, work and checkpoint included",
       c do
    enable!(c.store)
    %{task: task, first: first, clone: clone, run: run} = parked!("rebuilt on resume")
    work = node_work!(clone, run)
    {:ok, _} = HomeBundles.mirror(clone, ticket: task.id, repo: @repo, run: run, event: :ingest)

    File.rm_rf!(clone)

    assert {:ok, %{worker_pid: pid}} = Dispatch.resume(task.id, resume_opts())
    assert pid != first.worker_pid
    # The agent was started. Where does not matter here: the rebuilt clone holds a
    # commit no remote has, which keeps the resume on the primary (bd-ap53dg).
    assert_receive {:spawned, _node}, 5_000

    assert PrivateClone.clone?(clone)
    assert rev(clone, "refs/heads/" <> BranchNamer.derive(task)) == work.tip
    assert rev(clone, "refs/arbiter/checkpoint/" <> run) == work.checkpoint
    assert File.read!(Path.join(clone, "lib/untracked.ex")) == "untracked work\n"
    assert git!(clone, ["status", "--porcelain"]) =~ " M README.md"
  end

  # A rebuild the boot step's per-ticket timeout killed after attaching the clone leaves
  # it on disk with its marker: a directory, on its branch, but without the run's work.
  test "a clone a killed rebuild left half built (its marker still there) is rebuilt, not resumed in",
       c do
    enable!(c.store)
    %{task: task, first: first, clone: clone, run: run} = parked!("half built")
    work = node_work!(clone, run)
    {:ok, _} = HomeBundles.mirror(clone, ticket: task.id, repo: @repo, run: run, event: :ingest)
    branch = BranchNamer.derive(task)

    %{clone: ^clone, marker: marker} =
      half_built!(c.sandbox.repo, branch, base: PrivateClone.base(clone))

    assert PrivateClone.clone?(clone)
    refute File.exists?(Path.join(clone, "lib/untracked.ex"))
    assert HomeBundles.Rehydrate.marker_present?(clone, c.sandbox.repo)
    refute HomeBundles.Rehydrate.marker_present?(clone, nil)

    assert {:ok, %{worker_pid: pid}} = Dispatch.resume(task.id, resume_opts())
    assert pid != first.worker_pid
    assert_receive {:spawned, _node}, 5_000

    refute File.exists?(marker)
    refute HomeBundles.Rehydrate.marker_present?(clone, c.sandbox.repo)
    assert rev(clone, "refs/heads/" <> branch) == work.tip
    assert rev(clone, "refs/arbiter/checkpoint/" <> run) == work.checkpoint
    assert File.read!(Path.join(clone, "lib/untracked.ex")) == "untracked work\n"
    assert git!(clone, ["status", "--porcelain"]) =~ " M README.md"
  end

  test "mirroring off: a clone with a marker is resumed in as it is, nothing could rebuild it",
       c do
    enable!(c.store)
    %{task: task, clone: clone, run: run} = parked!("half built, then switched off")
    node_work!(clone, run)
    {:ok, _} = HomeBundles.mirror(clone, ticket: task.id, repo: @repo, run: run, event: :ingest)

    %{clone: ^clone, marker: marker} =
      half_built!(c.sandbox.repo, BranchNamer.derive(task), base: PrivateClone.base(clone))

    enable!(c.store, enabled: false)

    assert {:ok, %{worker_pid: _}} = Dispatch.resume(task.id, resume_opts())
    assert_receive {:spawned, _node}, 5_000
    assert File.exists?(marker)
    refute File.exists?(Path.join(clone, "lib/untracked.ex"))
  end

  test "nothing mirrored for the ticket: the resume is refused with :no_outpost, as before",
       c do
    enable!(c.store)
    %{task: task, clone: clone} = parked!("never mirrored")
    File.rm_rf!(clone)

    assert {:error, :no_outpost} = Dispatch.resume(task.id, resume_opts())
    refute File.exists?(clone)
  end

  test "mirroring off: the store is not consulted and the resume is refused with :no_outpost",
       c do
    enable!(c.store)
    %{task: task, clone: clone, run: run} = parked!("mirrored, then switched off")
    node_work!(clone, run)
    {:ok, _} = HomeBundles.mirror(clone, ticket: task.id, repo: @repo, run: run, event: :ingest)
    File.rm_rf!(clone)

    enable!(c.store, enabled: false)

    assert {:error, :no_outpost} = Dispatch.resume(task.id, resume_opts())
    refute File.exists?(clone)
  end
end
