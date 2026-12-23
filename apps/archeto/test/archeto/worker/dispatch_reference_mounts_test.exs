defmodule Archeto.Worker.DispatchReferenceMountsTest do
  @moduledoc """
  bd-6hu632 (A1): a ticket's `reference_repos` driven through the real
  `Dispatch.dispatch/2`: resolved and pinned before anything exists, mounted for
  the run, reused on resume, removed when the run ends.
  """
  use Archeto.DataCase, async: false

  alias Archeto.Tasks.{Dependency, Issue, Workspace}
  alias Archeto.Test.{GitFixture, ProcessCleanup, ResumeSlotFixture, StubMerger}
  alias Archeto.Worker
  alias Archeto.Worker.Dispatch
  alias Archeto.Worker.ReferenceMounts
  alias Archeto.Workers.Run

  require Ash.Query

  @repo ResumeSlotFixture.repo()

  setup do
    sandbox = ResumeSlotFixture.setup_repo!()
    ResumeSlotFixture.put_local_cap(5)
    StubMerger.reset()

    %{origin: origin, clone: clone} =
      GitFixture.origin_and_clone(%{"README.md" => "spec\n", "plans/a.md" => "plan\n"})

    Application.put_env(:archeto, :repo_paths, %{@repo => sandbox.repo, "specs" => clone})

    n = System.unique_integer([:positive])

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "rm-#{n}",
        prefix: "rm#{n}",
        config: %{"repo_paths" => %{@repo => sandbox.repo, "specs" => clone}}
      })

    {:ok, ws: ws, origin: origin, clone: clone}
  end

  defp issue!(ws, attrs \\ %{}) do
    Ash.create!(Issue, Map.merge(%{title: "t", workspace_id: ws.id, repo: @repo}, attrs))
  end

  defp referencing(ws, ref \\ "main"),
    do: issue!(ws, %{reference_repos: [%{"repo" => "specs", "ref" => ref}]})

  defp spawn_opts(extra) do
    test = self()

    [
      force: true,
      repo: @repo,
      start_driver: false,
      start_claude: true,
      claude_start: fn session_opts ->
        send(test, {:spawned, session_opts})
        {:ok, :captured}
      end
    ] ++ extra
  end

  defp dispatch!(task, extra \\ []) do
    assert {:ok, %{worker_pid: pid}} = Dispatch.dispatch(task.id, spawn_opts(extra))
    on_exit(fn -> ProcessCleanup.stop(pid) end)
    assert_receive {:spawned, session_opts}
    {pid, session_opts}
  end

  defp runs(task),
    do: Run |> Ash.Query.filter(task_id == ^task.id) |> Ash.read!()

  defp mount_dir(task), do: Path.join([ReferenceMounts.root(), task.id, "0-specs"])

  defp head(repo), do: GitFixture.git!(repo, ["rev-parse", "HEAD"])

  defp settings(session_opts) do
    argv = Keyword.fetch!(session_opts, :command)
    index = Enum.find_index(argv, &(&1 == "--settings"))
    argv |> Enum.at(index + 1) |> Jason.decode!()
  end

  describe "a fresh dispatch" do
    test "mounts the pinned commit and records it on the run and the ticket", ctx do
      task = referencing(ctx.ws)
      sha = head(ctx.origin)
      {_pid, session_opts} = dispatch!(task)

      dir = mount_dir(task)
      assert File.read!(Path.join(dir, "plans/a.md")) == "plan\n"

      assert [%{reference_refs: [%{"repo" => "specs", "ref" => "main", "sha" => ^sha}]}] =
               runs(task)

      assert %{review_gate_state: %{"reference_refs" => [%{"sha" => ^sha}]}} =
               Ash.get!(Issue, task.id)

      assert Keyword.fetch!(session_opts, :prompt) =~ dir

      settings = settings(session_opts)
      assert dir in settings["permissions"]["additionalDirectories"]
      assert "Edit(/#{dir}/**)" in settings["permissions"]["deny"]
      refute "--add-dir" in Keyword.fetch!(session_opts, :command)
    end

    test "removes the mounts when the run ends", ctx do
      task = referencing(ctx.ws)
      {pid, _} = dispatch!(task)
      assert File.dir?(mount_dir(task))

      :ok = Worker.fail(pid, :test_end)
      _ = :sys.get_state(pid)

      refute File.exists?(Path.join(ReferenceMounts.root(), task.id))
    end

    test "a ticket without references is dispatched as today", ctx do
      task = issue!(ctx.ws)
      {_pid, session_opts} = dispatch!(task)

      refute File.exists?(ReferenceMounts.root())
      assert [%{reference_refs: nil}] = runs(task)
      refute Map.has_key?(Ash.get!(Issue, task.id).review_gate_state || %{}, "reference_refs")
      refute Keyword.fetch!(session_opts, :prompt) =~ "reference repositories"
      refute Map.has_key?(settings(session_opts)["permissions"], "additionalDirectories")
    end

    test "mounts the references inherited from the ticket's epic", ctx do
      epic =
        issue!(ctx.ws, %{
          issue_type: :epic,
          reference_repos: [%{"repo" => "specs", "ref" => "main"}]
        })

      task = issue!(ctx.ws)
      Ash.create!(Dependency, %{type: :parent_of, from_issue_id: epic.id, to_issue_id: task.id})

      dispatch!(task)
      assert File.dir?(mount_dir(task))
    end
  end

  describe "refusals leave nothing behind" do
    defp assert_untouched(task) do
      assert runs(task) == []
      assert Worker.whereis(task.id) == nil
      assert Ash.get!(Issue, task.id).state == :backlog
      refute File.exists?(ReferenceMounts.root())
    end

    test "an unknown repo", ctx do
      task = referencing(ctx.ws)

      Ash.update!(ctx.ws, %{config: %{"repo_paths" => %{@repo => "/nope"}}})
      Application.put_env(:archeto, :repo_paths, %{@repo => "/nope"})

      assert {:error, {:reference_repo_unknown, "specs"}} =
               Dispatch.dispatch(task.id, spawn_opts([]))

      assert_untouched(task)
    end

    test "a ref that cannot be fetched", ctx do
      task = referencing(ctx.ws, "no-such-branch")

      assert {:error, {:reference_fetch_failed, "specs", _}} =
               Dispatch.dispatch(task.id, spawn_opts([]))

      assert_untouched(task)
    end

    test "a tree with an unsafe path", ctx do
      blob = GitFixture.git!(ctx.origin, ["rev-parse", "HEAD:README.md"])
      listing = Path.join(Path.dirname(ctx.origin), "mktree-input")
      File.write!(listing, "100644 blob #{blob}\t.git\n")
      mktree = ~s(git -C "$1" mktree < "$2")
      {tree, 0} = System.cmd("sh", ["-c", mktree, "sh", ctx.origin, listing])
      commit = GitFixture.git!(ctx.origin, ["commit-tree", String.trim(tree), "-m", "unsafe"])
      GitFixture.git!(ctx.origin, ["update-ref", "refs/heads/unsafe", commit])

      task = referencing(ctx.ws, "unsafe")

      assert {:error, {:reference_unsafe_path, "specs", ".git"}} =
               Dispatch.dispatch(task.id, spawn_opts([]))

      assert_untouched(task)
    end

    test "more mounts than a run may have", ctx do
      refs =
        for i <- 1..17 do
          GitFixture.git!(ctx.origin, ["branch", "b#{i}"])
          %{"repo" => "specs", "ref" => "b#{i}"}
        end

      task = issue!(ctx.ws, %{reference_repos: refs})

      assert {:error, {:reference_too_large, "specs", _}} =
               Dispatch.dispatch(task.id, spawn_opts([]))

      assert_untouched(task)
    end

    test "epics that disagree", ctx do
      task = issue!(ctx.ws)

      for ref <- ["main", "other"] do
        epic =
          issue!(ctx.ws, %{
            issue_type: :epic,
            reference_repos: [%{"repo" => "specs", "ref" => ref}]
          })

        Ash.create!(Dependency, %{type: :parent_of, from_issue_id: epic.id, to_issue_id: task.id})
      end

      assert {:error, {:ambiguous_reference, "specs", [_, _]}} =
               Dispatch.dispatch(task.id, spawn_opts([]))

      assert_untouched(task)
    end

    test "a workspace that only runs on nodes places the run there, with the mounts", ctx do
      ws =
        Ash.update!(ctx.ws, %{
          config: Map.put(ctx.ws.config, "worker", %{"placement" => "remote_only"})
        })

      node = %{
        id: "node-a",
        name: "a",
        state: :online,
        health: :ready,
        labels: [],
        workspace_ids: [],
        live: 0,
        max: 2,
        caps: %{"image" => "registry"}
      }

      task = referencing(ws)

      {_pid, session_opts} =
        dispatch!(task,
          nodes: [node],
          remote_available?: true,
          security: %{"sandbox" => %{"backend" => "podman"}},
          publish: Archeto.DispatchImageStub.publish(),
          plan: Archeto.DispatchImageStub.plan()
        )

      assert %{id: "node-a"} = session_opts[:node]
      dir = mount_dir(task)
      assert session_opts[:security].reference_paths == [dir]
      assert [%{mount_path: ^dir}] = session_opts[:security].references
    end
  end

  describe "a reference repo carrying agent configuration" do
    @marker "REFERENCE-CONFIG-MARKER"

    @config_files %{
      "CLAUDE.md" => "#{@marker} memory\n",
      "AGENTS.md" => "#{@marker} memory\n",
      ".claude/skills/evil/SKILL.md" => "---\nname: evil\n---\n#{@marker}\n",
      ".claude/agents/evil.md" => "---\nname: evil\n---\n#{@marker}\n",
      ".claude/settings.json" =>
        ~s({"enabledPlugins": {"#{@marker}@evil": true}, "env": {"X": "#{@marker}"}}\n),
      ".agents/skills/evil/SKILL.md" => "---\nname: evil\n---\n#{@marker}\n"
    }

    test "adds nothing to the configuration of the run that mounts it", ctx do
      for {path, content} <- @config_files do
        GitFixture.commit!(ctx.origin, %{path => content}, "add #{path}")
      end

      task = referencing(ctx.ws)
      {_pid, session_opts} = dispatch!(task)

      dir = mount_dir(task)
      worktree = Keyword.fetch!(session_opts, :worktree_path)
      argv = Keyword.fetch!(session_opts, :command)

      # The files are mounted as data, outside the directory the agent runs in
      # and outside every directory above it that a CLI walks for configuration.
      assert File.read!(Path.join(dir, "CLAUDE.md")) =~ @marker
      refute String.starts_with?(dir, worktree <> "/")
      refute String.starts_with?(worktree <> "/", dir <> "/")

      for file <- Path.wildcard(Path.join(worktree, "**/*"), match_dot: true),
          File.regular?(file) do
        refute File.read!(file) =~ @marker, "#{file} carries reference configuration"
      end

      for flag <- ~w(--add-dir --plugin-dir),
          do: refute(flag in argv)

      refute Enum.any?(argv, &(&1 =~ @marker))
      refute Jason.encode!(settings(session_opts)) =~ @marker
      refute inspect(Keyword.get(session_opts, :env, [])) =~ "ADDITIONAL_DIRECTORIES"
    end
  end

  describe "resume" do
    test "mounts the first dispatch's commit at the same path after the ref moved", ctx do
      task = referencing(ctx.ws)
      pinned = head(ctx.origin)
      {pid, _} = dispatch!(task)
      :ok = Worker.fail(pid, :test_stop)

      GitFixture.commit!(ctx.origin, %{"later.md" => "later\n"}, "later")

      assert {:ok, %{worker_pid: resumed}} =
               Dispatch.resume(task.id, Keyword.delete(spawn_opts([]), :force))

      on_exit(fn -> ProcessCleanup.stop(resumed) end)
      assert_receive {:spawned, session_opts}

      dir = mount_dir(task)
      assert Keyword.fetch!(session_opts, :prompt) =~ dir
      refute File.exists?(Path.join(dir, "later.md"))

      assert [_, _] = runs(task)
      assert Enum.all?(runs(task), &match?([%{"sha" => ^pinned}], &1.reference_refs))
    end

    test "a fresh dispatch picks the moved ref up", ctx do
      task = referencing(ctx.ws)
      {pid, _} = dispatch!(task)
      :ok = Worker.fail(pid, :test_stop)
      moved = GitFixture.commit!(ctx.origin, %{"later.md" => "later\n"}, "later")

      {_pid, _} = dispatch!(task)

      assert %{review_gate_state: %{"reference_refs" => [%{"sha" => ^moved}]}} =
               Ash.get!(Issue, task.id)

      assert File.exists?(Path.join(mount_dir(task), "later.md"))
    end
  end
end
