defmodule Archeto.Worker.ReviewGateReferenceMountsTest do
  @moduledoc """
  bd-6hu632: the gate's reviewer and fix-round passes mount the commits the
  implementer's dispatch pinned, even after the ref has moved.
  """
  use Archeto.DataCase, async: false

  alias Archeto.Tasks.{Issue, PullRequest, Workspace}
  alias Archeto.Test.{GitFixture, ResumeSlotFixture}
  alias Archeto.Worker.ReferenceMounts
  alias Archeto.Worker.ReviewGate
  alias Archeto.Worker.RunReferences

  @repo ResumeSlotFixture.repo()

  setup do
    sandbox = ResumeSlotFixture.setup_repo!()

    %{origin: origin, clone: clone} =
      GitFixture.origin_and_clone(%{"README.md" => "spec\n", "plans/a.md" => "plan\n"})

    repo_paths = %{@repo => sandbox.repo, "specs" => clone}
    Application.put_env(:archeto, :repo_paths, repo_paths)

    n = System.unique_integer([:positive])

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "rgref-#{n}",
        prefix: "rg#{n}",
        config: %{"repo_paths" => repo_paths}
      })

    task =
      Ash.create!(Issue, %{
        title: "t",
        workspace_id: ws.id,
        repo: @repo,
        reference_repos: [%{"repo" => "specs", "ref" => "main"}]
      })

    # The mounts are read-only trees and no worker runs here to remove them.
    on_exit(fn ->
      for suffix <- ["#r1", "#impl1"], do: ReferenceMounts.remove(task.id <> suffix)
    end)

    {:ok, ws: ws, task: task, origin: origin, worktree: sandbox.repo}
  end

  # What a fresh dispatch leaves on the ticket.
  defp pin!(task) do
    {:ok, mounts} = RunReferences.resolve(task)
    :ok = RunReferences.record(task.id, mounts)
    [%{sha: sha}] = mounts
    sha
  end

  defp state(ctx, pass_id) do
    %{
      task_id: ctx.task.id,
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

  # Answers the `Worker.report/3` calls a session build makes.
  defp report_sink, do: spawn_link(&report_loop/0)

  defp report_loop do
    receive do
      {:"$gen_call", from, _msg} ->
        GenServer.reply(from, :ok)
        report_loop()
    end
  end

  defp build(ctx, role, pass_id) do
    revision = if role == :implementer, do: {:claude, nil, nil}

    ReviewGate.build_session_opts(
      state(ctx, pass_id),
      report_sink(),
      role,
      "do the pass",
      nil,
      revision
    )
  end

  defp settings(opts) do
    argv = Keyword.fetch!(opts, :command)
    index = Enum.find_index(argv, &(&1 == "--settings"))
    argv |> Enum.at(index + 1) |> Jason.decode!()
  end

  for {role, suffix} <- [reviewer: "#r1", implementer: "#impl1"] do
    test "the #{role} pass mounts the implementer's commit after the ref moved", ctx do
      sha = pin!(ctx.task)
      GitFixture.commit!(ctx.origin, %{"later.md" => "later\n"}, "later")

      pass_id = ctx.task.id <> unquote(suffix)
      assert {:ok, opts} = build(ctx, unquote(role), pass_id)

      dir = Path.join(ReferenceMounts.scope_dir(pass_id), "0-specs")
      assert File.read!(Path.join(dir, "plans/a.md")) == "plan\n"
      refute File.exists?(Path.join(dir, "later.md"))

      assert opts[:prompt] =~ dir
      assert opts[:prompt] =~ String.slice(sha, 0, 12)
      assert dir in settings(opts)["permissions"]["additionalDirectories"]
      assert "Edit(/#{dir}/**)" in settings(opts)["permissions"]["deny"]
      refute "--add-dir" in opts[:command]
    end
  end

  test "a ticket with no pinned references gets the pass it got before", ctx do
    assert {:ok, opts} = build(ctx, :reviewer, ctx.task.id <> "#r1")

    refute File.exists?(ReferenceMounts.root())
    assert opts[:prompt] == "do the pass"
    refute Map.has_key?(settings(opts)["permissions"], "additionalDirectories")
  end

  test "a pass whose pinned repo is gone is refused rather than run without it", ctx do
    pin!(ctx.task)
    Application.put_env(:archeto, :repo_paths, %{@repo => ctx.worktree})

    Ash.update!(Ash.get!(Workspace, ctx.ws.id), %{
      config: %{"repo_paths" => %{@repo => ctx.worktree}}
    })

    assert {:error, {:reference_repo_unknown, "specs"}} =
             build(ctx, :reviewer, ctx.task.id <> "#r1")
  end

  test "the pins are not re-read from the ticket's reference_repos", ctx do
    sha = pin!(ctx.task)
    Ash.update!(Ash.get!(Issue, ctx.task.id), %{reference_repos: []})
    :ok = PullRequest.record_review_gate(ctx.task.id, %{"unrelated" => true})

    assert [%{sha: ^sha}] = RunReferences.pinned(ctx.task.id <> "#r2")
  end
end
