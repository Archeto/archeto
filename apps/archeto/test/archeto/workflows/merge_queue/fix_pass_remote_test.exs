defmodule Archeto.Workflows.MergeQueue.FixPassRemoteTest do
  @moduledoc """
  bd-bg87oz — a merge-queue CI fix pass placed on a node, from the primary's side:
  where it is decided, what the node is seeded with, and how its commits are
  pushed. The node is the `:nodes` row handed to placement; the agent's work is a
  commit in the pass's home clone (what a collected checkout leaves there). The
  node half is `ArchetoWeb.RemotePassTest`.
  """

  use Archeto.DataCase, async: false

  require Ash.Query

  alias Archeto.Nodes.Placement
  alias Archeto.Tasks.{Issue, PullRequest, Workspace}
  alias Archeto.Test.StubMerger
  alias Archeto.Worker
  alias Archeto.Worker.{BranchNamer, Watchdog, Worktree}
  alias Archeto.Workers.Run
  alias Archeto.Workflows.MergeQueue.{ConflictResolver, FixPassDispatcher}

  setup do
    tmp = Path.join(System.tmp_dir!(), "fpr-#{System.unique_integer([:positive])}")
    repo = Path.join(tmp, "repo")
    remote = Path.join(tmp, "remote.git")
    File.mkdir_p!(repo)

    {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", repo])
    configure!(repo)
    :ok = commit!(repo, "README.md", "hello\n", "i")
    {_, 0} = System.cmd("git", ["init", "-q", "--bare", "-b", "main", remote])
    {_, 0} = git(repo, ["remote", "add", "origin", remote])
    {_, 0} = git(repo, ["push", "-q", "origin", "main"])

    put_app_env(:archeto, :worktree_root, Path.join(tmp, "wt"))
    on_exit(fn -> File.rm_rf!(tmp) end)

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "fpr-ws-#{System.unique_integer([:positive])}",
        prefix: "fpr#{System.unique_integer([:positive])}",
        config: %{
          "worker" => %{"placement" => "prefer_remote"},
          "agent" => %{"security" => %{"sandbox" => %{"backend" => "podman"}}}
        }
      })

    issue = failing_ticket(ws, repo)
    inert_lane!(issue)

    {:ok, ws: ws, repo: repo, issue: issue, branch: BranchNamer.derive(issue), tmp: tmp}
  end

  test "a fix pass is placed on a node with room and its slot is given back", ctx do
    %{worker_pid: pid} = pass!(ctx, nodes: [node_row()])

    assert %{meta: %{placed_node_id: "node-a", role: :fix_pass}} = Worker.state(pid)
    assert Registry.lookup(Placement.Registry, ctx.issue.id) == []
  end

  describe "a registry node whose worker image cannot be published" do
    @image_tag "registry.gitlab.com/g/p/vstim/worker:abc"
    @publish_denied {:push_failed, "registry.gitlab.com/g/p/vstim/worker:abc", 125,
                     "requested access to the resource is denied"}

    defp registry_node, do: node_row(caps: %{"image" => "registry"})

    defp failing_publish(test) do
      [
        image: @image_tag,
        publish: [
          stub: fn _ctx ->
            send(test, :publish_attempted)
            {:error, @publish_denied}
          end
        ]
      ]
    end

    test "prefer_remote runs the pass on the primary instead of failing the spawn", ctx do
      %{worker_pid: pid} =
        pass!(ctx, nodes: [registry_node()], image_opts: failing_publish(self()))

      assert_received :publish_attempted
      refute Map.has_key?(Worker.state(pid).meta, :placed_node_id)
      assert Registry.lookup(Placement.Registry, ctx.issue.id) == []
    end

    test "remote_only holds the pass with the publish failure named, and starts no worker", ctx do
      set_placement!(ctx.ws, "remote_only")

      assert {:error, {:no_node_capacity, info}} =
               dispatch(ctx, nodes: [registry_node()], image_opts: failing_publish(self()))

      assert info.image_error == {:image_unavailable, @publish_denied}
      assert info.phrase =~ "image"
      assert info.message =~ "denied"
      assert Worker.whereis(ctx.issue.id) == nil
      assert Registry.lookup(Placement.Registry, ctx.issue.id) == []
    end

    test "a publish that works keeps the pass on the node", ctx do
      ok = [
        image: @image_tag,
        publish: [
          stub: fn _ctx ->
            {:ok,
             %{ref: "registry.gitlab.com/g/p/vstim/worker@sha256:" <> String.duplicate("a", 64)}}
          end
        ]
      ]

      %{worker_pid: pid} = pass!(ctx, nodes: [registry_node()], image_opts: ok)
      assert %{meta: %{placed_node_id: "node-a"}} = Worker.state(pid)
    end
  end

  describe "a placement timeout (bd-3jjt3p)" do
    # Building the spawn's opts is already past a zero deadline, so the pass's own
    # pre-ClaudeSession steps are what overrun, with no node involved.
    setup do
      put_app_env(:archeto, :node_placement, placement_timeout_ms: 0)
      :ok
    end

    defp dispatch_spawning(ctx, mode) do
      set_placement!(ctx.ws, mode)

      FixPassDispatcher.dispatch(%{
        task_id: ctx.issue.id,
        workspace_id: ctx.ws.id,
        repo_path: ctx.repo,
        repo: "test/repo",
        checks: [],
        start_claude: true,
        placement_opts: [remote_available?: true, nodes: [node_row()]],
        image_opts: ok_publish(),
        slot_admitted: true,
        pr_status: fn -> {:ok, %{status: :open, pipeline: :failed}} end
      })
    end

    test "holds a remote_only pass (no spawn_failed, ticket stays in Merging)", ctx do
      assert {:error, {:no_node_capacity, info}} = dispatch_spawning(ctx, "remote_only")
      assert info.refused == "placement_timeout"

      pid = Worker.whereis(ctx.issue.id)
      on_exit(fn -> stop_quietly(pid) end)
      assert %{state: :finished, outcome: :interrupted, meta: meta} = Worker.state(pid)
      assert meta.stop_reason.category == :placement_refused
      assert Ash.get!(Issue, ctx.issue.id).state == :merging
    end
  end

  # bd-93ff21: an in-place pass restores the gitignored per-run files its checkout
  # lacks before the agent is launched.
  test "a fix pass's checkout has its MCP config and attachments when the agent starts", ctx do
    put_app_env(
      :archeto,
      Archeto.MCP,
      Keyword.put(Application.get_env(:archeto, Archeto.MCP, []), :inject_config, true)
    )

    put_app_env(
      :archeto,
      :attachments,
      Keyword.merge(Application.get_env(:archeto, :attachments, []),
        materialize: true,
        root: Path.join(ctx.tmp, "attachments")
      )
    )

    {:ok, _} =
      Archeto.Attachments.create(ctx.issue, %{data: "spec\n", filename: "spec.txt"},
        source: "worker"
      )

    test = self()

    session_start = fn opts ->
      worktree = Keyword.fetch!(opts, :worktree_path)

      send(test, {
        :run_files,
        File.read(Path.join(worktree, ".mcp.json")),
        File.read(Path.join(worktree, ".arbiter/attachments/spec.txt"))
      })

      {:ok, make_ref()}
    end

    pass!(ctx,
      nodes: [node_row(live: 2, max: 2)],
      extra: %{start_claude: true, claude_command: ["true"], session_start: session_start}
    )

    assert_received {:run_files, {:ok, mcp}, {:ok, "spec\n"}}
    assert %{"mcpServers" => %{"archeto" => _}} = Jason.decode!(mcp)
  end

  # bd-614852: the prompt a cluster-placed pass is spawned with depends on the node.
  describe "a dialyzer failure's briefing" do
    defp spawned_prompt(ctx, caps) do
      test = self()

      session_start = fn opts ->
        send(test, {:spawn_prompt, Keyword.fetch!(opts, :prompt)})
        {:ok, make_ref()}
      end

      pass!(ctx,
        nodes: [node_row(caps: Map.put(caps, "image", "registry"))],
        extra: %{
          start_claude: true,
          claude_command: ["true"],
          session_start: session_start,
          checks: [%{name: "mix audit", summary: "lib/foo.ex:12:invalid_contract"}]
        }
      )

      assert_received {:spawn_prompt, prompt}
      prompt
    end

    test "on a cluster node says not to run dialyzer", ctx do
      assert spawned_prompt(ctx, %{"backend" => "k8s"}) =~ "Do NOT run `mix dialyzer`"
    end

    test "on a machine node carries no such note", ctx do
      refute spawned_prompt(ctx, %{}) =~ "Do NOT run `mix dialyzer`"
    end
  end

  test "a visual hand-off is staged in the pass's checkout, and nothing is committed", ctx do
    stage = fn path ->
      # Delivery is finished before the pass has a worker, let alone an agent.
      nil = Worker.whereis(ctx.issue.id)
      File.mkdir_p!(Path.join(path, ".arbiter/visual-actual"))
      File.write!(Path.join(path, ".arbiter/visual-actual/a.png"), "png")
      {:ok, [%{baseline: "e2e/a.png", actual: "a.png", diff: nil}]}
    end

    {:ok, %{worktree_path: wt, worker_pid: pid}} =
      dispatch(ctx,
        nodes: [node_row()],
        extra: %{
          visual_handoff: %{adapter: nil, mr_ref: "!1", head: "h"},
          visual_hand_off_fun: stage
        }
      )

    on_exit(fn -> stop_quietly(pid) end)
    assert File.read!(Path.join(wt, ".arbiter/visual-actual/a.png")) == "png"
    assert git_out(wt, ["status", "--porcelain"]) == ""
  end

  test "it stays on the primary when no node has room", ctx do
    %{worker_pid: pid} = pass!(ctx, nodes: [node_row(live: 2, max: 2)])

    refute Map.has_key?(Worker.state(pid).meta, :placed_node_id)
  end

  test "the node is seeded with the branch at its current origin head and origin/<target> at the forge tip",
       ctx do
    {branch_head, main_tip} = third_party_push!(ctx)
    {stale_main, 0} = git(ctx.repo, ["rev-parse", "refs/remotes/origin/main"])
    refute String.trim(stale_main) == main_tip

    %{worker_pid: pid, worktree_path: wt} = pass!(ctx, nodes: [node_row()])

    assert git_out(wt, ["rev-parse", "refs/heads/" <> ctx.branch]) == branch_head
    assert git_out(wt, ["rev-parse", "refs/remotes/origin/main"]) == main_tip
    assert %{meta: %{fix_pass_start_head: ^branch_head}} = Worker.state(pid)
  end

  test "the primary pushes the pass's commit, pinned to the head it was seeded from", ctx do
    %{worker_pid: pid, worktree_path: wt} = pass!(ctx, nodes: [node_row()])
    seeded = Worktree.remote_head(ctx.repo, ctx.branch)
    configure!(wt)
    :ok = commit!(wt, "fix.txt", "fixed\n", "the fix")
    fix = git_out(wt, ["rev-parse", "HEAD"])

    done!(pid)

    assert fix_run!(ctx.issue.id).outcome == :succeeded
    refute seeded == fix
    assert Worktree.remote_head(ctx.repo, ctx.branch) == fix
  end

  test "a pass that rewrote its branch is pushed with the lease, a rebase is not 'diverged'",
       ctx do
    %{worker_pid: pid, worktree_path: wt} = pass!(ctx, nodes: [node_row()])
    configure!(wt)
    # The node amended the commit it was seeded with.
    {_, 0} = git(wt, ["commit", "-q", "--amend", "-m", "branch edit, reworded"])
    rewritten = git_out(wt, ["rev-parse", "HEAD"])

    done!(pid)

    assert fix_run!(ctx.issue.id).outcome == :succeeded
    assert Worktree.remote_head(ctx.repo, ctx.branch) == rewritten
  end

  test "a third party's push after seeding makes the lease refuse and nothing is clobbered",
       ctx do
    %{worker_pid: pid, worktree_path: wt} = pass!(ctx, nodes: [node_row()])
    configure!(wt)
    # The pass amended (a rewrite), so a plain push would be rejected anyway; with the
    # lease pinned to the seeded head it is the intruder's commit that is protected.
    {_, 0} = git(wt, ["commit", "-q", "--amend", "-m", "reworded"])
    {intruder, _} = third_party_push!(ctx, tip_on_main?: false)

    done!(pid)

    assert %{state: :finished, outcome: :failed} = Worker.state(pid)
    assert fix_run!(ctx.issue.id).failure_reason =~ "push_failed"
    assert Worktree.remote_head(ctx.repo, ctx.branch) == intruder
  end

  describe "a ticket with reference repos (bd-6hu632)" do
    defp pin_reference!(ctx) do
      %{origin: origin, clone: clone} =
        Archeto.Test.GitFixture.origin_and_clone(%{"plan.md" => "plan\n"})

      put_app_env(:archeto, :repo_paths, %{"test/repo" => ctx.repo, "specs" => clone})
      # The mounts are read-only trees; no worker removes them in the direct tests.
      on_exit(fn -> Archeto.Worker.ReferenceMounts.remove(ctx.issue.id) end)

      task =
        Ash.update!(Ash.get!(Issue, ctx.issue.id), %{
          reference_repos: [%{"repo" => "specs", "ref" => "main"}]
        })

      {:ok, mounts} = Archeto.Worker.RunReferences.resolve(task)
      :ok = Archeto.Worker.RunReferences.record(task.id, mounts)
      [%{sha: sha}] = mounts
      %{sha: sha, origin: origin}
    end

    defp reference_dir(ctx),
      do: Path.join(Archeto.Worker.ReferenceMounts.scope_dir(ctx.issue.id), "0-specs")

    test "a fix pass is placed on a node with the pinned mounts", ctx do
      %{sha: sha} = pin_reference!(ctx)

      %{worker_pid: pid} = pass!(ctx, nodes: [node_row()], image_opts: ok_publish())

      assert %{meta: %{placed_node_id: "node-a", reference_refs: [%{"sha" => ^sha}]}} =
               Worker.state(pid)
    end

    test "a conflict pass is placed on a node with the pinned mounts", ctx do
      %{sha: sha} = pin_reference!(ctx)
      # A target that moved, so there is something to resolve.
      third_party_push!(ctx)

      assert {:ok, %{worker_pid: pid}} =
               ConflictResolver.resolve(%{
                 task_id: ctx.issue.id,
                 workspace_id: ctx.ws.id,
                 repo_path: ctx.repo,
                 repo: "test/repo",
                 start_claude: false,
                 slot_admitted: true,
                 placement_opts: [remote_available?: true, nodes: [node_row()]],
                 image_opts: ok_publish()
               })

      on_exit(fn -> stop_quietly(pid) end)

      assert %{meta: %{placed_node_id: "node-a", reference_refs: [%{"sha" => ^sha}]}} =
               Worker.state(pid)
    end

    test "a fix pass on the primary mounts the pinned commit after the ref moved", ctx do
      %{sha: sha, origin: origin} = pin_reference!(ctx)
      Archeto.Test.GitFixture.commit!(origin, %{"later.md" => "later\n"}, "later")
      test = self()

      session_start = fn opts ->
        send(test, {:spawned, opts})
        {:ok, make_ref()}
      end

      %{worker_pid: pid} =
        pass!(ctx,
          nodes: [node_row(live: 2, max: 2)],
          extra: %{start_claude: true, claude_command: ["true"], session_start: session_start}
        )

      assert_received {:spawned, opts}
      dir = reference_dir(ctx)
      assert File.read!(Path.join(dir, "plan.md")) == "plan\n"
      refute File.exists?(Path.join(dir, "later.md"))
      assert opts[:prompt] =~ dir
      assert %{meta: %{reference_refs: [%{"sha" => ^sha}]}} = Worker.state(pid)
      assert opts[:security] == nil or opts[:security].reference_paths == [dir]
    end

    test "a conflict pass's spawn carries the mounts to the sandbox and the adapter", ctx do
      pin_reference!(ctx)
      task = Ash.get!(Issue, ctx.issue.id)

      context = %{
        workspace: ctx.ws,
        repo: "test/repo",
        task: task,
        branch: ctx.branch,
        target_branch: "main"
      }

      assert {:ok, opts} =
               ConflictResolver.session_opts(
                 self(),
                 ctx.repo,
                 context,
                 %{},
                 :codex,
                 nil,
                 []
               )

      dir = reference_dir(ctx)
      assert File.read!(Path.join(dir, "plan.md")) == "plan\n"
      assert opts[:prompt] =~ dir
      assert opts[:security].reference_paths == [dir]
    end
  end

  # ---- fixtures -------------------------------------------------------------

  defp node_row(attrs \\ []) do
    Map.merge(
      %{
        id: "node-a",
        name: "a",
        state: :online,
        health: :ready,
        labels: [],
        workspace_ids: [],
        caps: %{"image" => "registry"},
        live: 0,
        max: 2
      },
      Map.new(attrs)
    )
  end

  defp ok_publish do
    [
      image: "registry.gitlab.com/g/p/vstim/worker:abc",
      publish: [
        stub: fn _ctx ->
          {:ok,
           %{ref: "registry.gitlab.com/g/p/vstim/worker@sha256:" <> String.duplicate("a", 64)}}
        end
      ]
    ]
  end

  defp pass!(ctx, opts) do
    {:ok, %{worker_pid: pid} = info} = dispatch(ctx, opts)
    on_exit(fn -> stop_quietly(pid) end)
    info
  end

  defp dispatch(ctx, opts) do
    placement = [remote_available?: true] ++ Keyword.take(opts, [:nodes])

    FixPassDispatcher.dispatch(
      Map.merge(
        %{
          task_id: ctx.issue.id,
          workspace_id: ctx.ws.id,
          repo_path: ctx.repo,
          repo: "test/repo",
          checks: [],
          start_claude: false,
          placement_opts: placement,
          image_opts: Keyword.get(opts, :image_opts, ok_publish()),
          slot_admitted: true,
          pr_status: fn -> {:ok, %{status: :open, pipeline: :failed}} end
        },
        Keyword.get(opts, :extra, %{})
      )
    )
  end

  defp set_placement!(ws, mode) do
    config = put_in(ws.config, ["worker", "placement"], mode)
    Ash.update!(ws, %{config: config}, action: :update)
  end

  # A ticket Merging with PR #77, its branch pushed.
  defp failing_ticket(ws, repo) do
    {:ok, issue} =
      Ash.create(Issue, %{title: "red ci", workspace_id: ws.id, acceptance: "- works"})

    branch = BranchNamer.derive(issue)
    {_, 0} = git(repo, ["checkout", "-q", "-b", branch])
    :ok = commit!(repo, "feature.txt", "feature\n", "branch edit")
    {_, 0} = git(repo, ["push", "-q", "origin", branch])
    {_, 0} = git(repo, ["checkout", "-q", "main"])

    issue
    |> Ash.update!(%{}, action: :promote)
    |> Ash.update!(%{}, action: :start)
    |> Ash.update!(%{pr_ref: "#77"}, action: :open_pr)
  end

  defp third_party_push!(ctx, opts \\ []) do
    other = Path.join(ctx.tmp, "other-#{System.unique_integer([:positive])}")
    {_, 0} = System.cmd("git", ["clone", "-q", Path.join(ctx.tmp, "remote.git"), other])
    configure!(other)

    {_, 0} = git(other, ["checkout", "-q", ctx.branch])
    :ok = commit!(other, "third.txt", "third party\n", "third party on the branch")
    {_, 0} = git(other, ["push", "-q", "origin", ctx.branch])
    branch_head = git_out(other, ["rev-parse", "HEAD"])

    main_tip =
      if Keyword.get(opts, :tip_on_main?, true) do
        {_, 0} = git(other, ["checkout", "-q", "main"])
        :ok = commit!(other, "NEWER.md", "newer\n", "main moved")
        {_, 0} = git(other, ["push", "-q", "origin", "main"])
        git_out(other, ["rev-parse", "HEAD"])
      end

    {branch_head, main_tip}
  end

  defp done!(pid) do
    send(pid, {:__claude_session_done__, "sentinel"})
    _ = :sys.get_state(pid)
    :ok
  catch
    :exit, _ -> :ok
  end

  defp fix_run!(task_id) do
    [run] =
      Run
      |> Ash.Query.filter(task_id == ^task_id and kind == :fix_pass)
      |> Ash.Query.sort(started_at: :desc)
      |> Ash.Query.limit(1)
      |> Ash.read!()

    run
  end

  defp inert_lane!(issue) do
    lane = PullRequest.lane(adapter: StubMerger, interval_ms: 60_000, initial_delay_ms: 60_000)
    Ash.update!(Ash.get!(Issue, issue.id), %{merge_watch: lane}, action: :record_merge_watch)

    on_exit(fn ->
      case Watchdog.whereis(issue.id) do
        nil -> :ok
        pid -> Archeto.ProcessTeardown.stop_child(Archeto.Worker.WatchdogSupervisor, pid)
      end
    end)
  end

  defp git(path, args), do: System.cmd("git", ["-C", path | args], stderr_to_stdout: true)

  defp git_out(path, args) do
    {out, 0} = git(path, args)
    String.trim(out)
  end

  defp configure!(path) do
    {_, 0} = git(path, ["config", "user.email", "t@e.com"])
    {_, 0} = git(path, ["config", "user.name", "T"])
    {_, 0} = git(path, ["config", "commit.gpgsign", "false"])
    :ok
  end

  defp commit!(path, file, content, msg) do
    File.write!(Path.join(path, file), content)
    {_, 0} = git(path, ["add", file])
    {_, 0} = git(path, ["commit", "-q", "-m", msg])
    :ok
  end

  defp stop_quietly(pid),
    do: Archeto.ProcessTeardown.stop_child(Archeto.Worker.Supervisor, pid)

  describe "sandbox.families per-model-family overrides (bd-28qpm9)" do
    test "families.google.backend bwrap under remote_only runs agy fix pass locally on bwrap without holding",
         ctx do
      ws =
        Ash.update!(
          ctx.ws,
          %{
            config: %{
              "worker" => %{"placement" => "remote_only"},
              "agent" => %{
                "type" => "gemini",
                "security" => %{
                  "sandbox" => %{
                    "backend" => "podman",
                    "families" => %{"google" => %{"backend" => "bwrap"}}
                  }
                }
              }
            }
          },
          action: :update
        )

      {:ok, %{worker_pid: pid, worktree_path: wt}} =
        FixPassDispatcher.dispatch(%{
          task_id: ctx.issue.id,
          workspace_id: ws.id,
          repo_path: ctx.repo,
          repo: "test/repo",
          start_claude: false,
          placement_opts: [nodes: [node_row()], remote_available?: true],
          slot_admitted: true,
          pr_status: fn -> {:ok, %{status: :open, pipeline: :failed}} end
        })

      on_exit(fn -> stop_quietly(pid) end)
      assert Archeto.Worker.GitLayout.existing(wt) == :linked_worktree
      refute Map.has_key?(Worker.state(pid).meta, :placed_node_id)
      assert Archeto.Worker.ContainerSpawn.pass_policy(ws, "test/repo", :gemini, wt) == nil
      assert Archeto.Worker.ContainerSpawn.pass_policy(ws, "test/repo", :claude, wt) != nil
    end
  end
end
