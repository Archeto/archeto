defmodule Archeto.Worker.DispatchStoryContextTest do
  @moduledoc """
  bd-2jtoqw (A3): a child of an epic with a `story_context`, driven through the
  real `Dispatch.dispatch/2`: the planning folder is mounted at one pinned
  commit, listed first and read first, for the implementer and every later pass.
  """
  use Archeto.DataCase, async: false

  alias Archeto.Tasks.{Dependency, Issue, Workspace}
  alias Archeto.Test.{GitFixture, ProcessCleanup, ResumeSlotFixture, StubMerger}
  alias Archeto.Worker.Dispatch
  alias Archeto.Worker.ReferenceMounts
  alias Archeto.Worker.ReviewGate
  alias Archeto.Workers.Run

  require Ash.Query

  @repo ResumeSlotFixture.repo()

  setup do
    sandbox = ResumeSlotFixture.setup_repo!()
    ResumeSlotFixture.put_local_cap(5)
    StubMerger.reset()

    %{origin: origin, clone: clone} = GitFixture.origin_and_clone(%{"README.md" => "spec\n"})

    GitFixture.git!(origin, ["checkout", "-q", "-b", "story/auth"])

    GitFixture.commit!(
      origin,
      %{"plans/auth/where.md" => "where it stands\n", "plans/other/no.md" => "no\n"},
      "plan"
    )

    GitFixture.git!(origin, ["checkout", "-q", "main"])

    repo_paths = %{@repo => sandbox.repo, "specs" => clone}
    Application.put_env(:archeto, :repo_paths, repo_paths)

    n = System.unique_integer([:positive])

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "sm-#{n}",
        prefix: "sm#{n}",
        config: %{"repo_paths" => repo_paths}
      })

    {:ok, ws: ws, origin: origin, clone: clone, worktree: sandbox.repo}
  end

  @context %{"repo" => "specs", "ref" => "story/auth", "path" => "plans/auth"}

  defp issue!(ws, attrs) do
    Ash.create!(Issue, Map.merge(%{title: "t", workspace_id: ws.id, repo: @repo}, attrs))
  end

  defp epic!(ws, context \\ @context),
    do: issue!(ws, %{issue_type: :epic, story_context: context})

  defp child!(ws, epic, attrs \\ %{}) do
    child = issue!(ws, attrs)
    Ash.create!(Dependency, %{type: :parent_of, from_issue_id: epic.id, to_issue_id: child.id})
    child
  end

  defp spawn_opts do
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
    ]
  end

  defp dispatch!(task) do
    assert {:ok, %{worker_pid: pid}} = Dispatch.dispatch(task.id, spawn_opts())
    on_exit(fn -> ProcessCleanup.stop(pid) end)
    assert_receive {:spawned, session_opts}
    session_opts
  end

  defp runs(task), do: Run |> Ash.Query.filter(task_id == ^task.id) |> Ash.read!()

  defp story_head(origin), do: GitFixture.git!(origin, ["rev-parse", "story/auth"])

  defp state(ctx, task, pass_id) do
    %{
      task_id: task.id,
      pass_id: pass_id,
      workspace_id: ctx.ws.id,
      repo: @repo,
      worktree_path: ctx.worktree,
      branch: "feature/x",
      target_branch: "main",
      review_checkout: nil,
      reviewer_provider: nil,
      reviewer_selection: nil,
      review_node: :local,
      fix_node: nil,
      timeout_ms: 60_000,
      round: 1
    }
  end

  defp report_sink, do: spawn_link(&report_loop/0)

  defp report_loop do
    receive do
      {:"$gen_call", from, _msg} ->
        GenServer.reply(from, :ok)
        report_loop()
    end
  end

  test "the implementer mounts the folder at the pinned commit and is told to read it first",
       ctx do
    epic = epic!(ctx.ws)
    task = child!(ctx.ws, epic, %{reference_repos: [%{"repo" => "specs", "ref" => "main"}]})
    sha = story_head(ctx.origin)

    session_opts = dispatch!(task)

    dir = Path.join([ReferenceMounts.root(), task.id, "0-specs", "plans/auth"])
    assert File.read!(Path.join(dir, "where.md")) == "where it stands\n"
    refute File.exists?(Path.join(dir, "no.md"))

    assert [%{reference_refs: [story, reference]}] = runs(task)

    assert %{
             "source" => "story_context",
             "sha" => ^sha,
             "subpath" => "plans/auth",
             "read_first" => true
           } = story

    assert %{"source" => "ticket", "ref" => "main"} = reference

    assert Keyword.fetch!(session_opts, :prompt) =~
             "- **Read this in full before you start.** `specs` at `origin/story/auth` " <>
               "(commit #{String.slice(sha, 0, 12)}): `#{dir}`"
  end

  for {role, suffix} <- [reviewer: "#r1", implementer: "#impl1"] do
    test "the #{role} pass reads the same commit after the story branch moved", ctx do
      task = child!(ctx.ws, epic!(ctx.ws))
      sha = story_head(ctx.origin)
      dispatch!(task)

      GitFixture.git!(ctx.origin, ["checkout", "-q", "story/auth"])
      GitFixture.commit!(ctx.origin, %{"plans/auth/later.md" => "later\n"}, "later")
      GitFixture.git!(ctx.origin, ["checkout", "-q", "main"])

      pass_id = task.id <> unquote(suffix)
      on_exit(fn -> ReferenceMounts.remove(pass_id) end)
      revision = if unquote(role) == :implementer, do: {:claude, nil, nil}

      assert {:ok, opts} =
               ReviewGate.build_session_opts(
                 state(ctx, task, pass_id),
                 report_sink(),
                 unquote(role),
                 "do the pass",
                 nil,
                 revision
               )

      dir = Path.join([ReferenceMounts.scope_dir(pass_id), "0-specs", "plans/auth"])
      assert File.exists?(Path.join(dir, "where.md"))
      refute File.exists?(Path.join(dir, "later.md"))
      assert opts[:prompt] =~ "Read this in full before you start."
      assert opts[:prompt] =~ String.slice(sha, 0, 12)
      assert opts[:prompt] =~ dir
    end
  end

  test "two equally near epics that disagree refuse dispatch, leaving nothing behind", ctx do
    a = epic!(ctx.ws)
    b = epic!(ctx.ws, %{@context | "path" => "plans/other"})
    task = child!(ctx.ws, a)
    Ash.create!(Dependency, %{type: :parent_of, from_issue_id: b.id, to_issue_id: task.id})

    assert {:error, {:ambiguous_story_context, ids} = reason} =
             Dispatch.dispatch(task.id, spawn_opts())

    assert ids == Enum.sort([a.id, b.id])
    assert ReferenceMounts.error_message(reason) =~ "ambiguous"
    assert runs(task) == []
    assert Ash.get!(Issue, task.id).state == :backlog
    refute File.exists?(ReferenceMounts.root())
  end

  test "a folder that is not on the branch refuses dispatch", ctx do
    task = child!(ctx.ws, epic!(ctx.ws, %{@context | "path" => "plans/missing"}))

    assert {:error, {:reference_path_missing, "specs", "plans/missing"}} =
             Dispatch.dispatch(task.id, spawn_opts())

    assert runs(task) == []
  end

  test "a child of an epic without one is dispatched as today", ctx do
    task = child!(ctx.ws, issue!(ctx.ws, %{issue_type: :epic}))
    session_opts = dispatch!(task)

    refute File.exists?(ReferenceMounts.root())
    refute Keyword.fetch!(session_opts, :prompt) =~ "reference repositories"
  end
end
