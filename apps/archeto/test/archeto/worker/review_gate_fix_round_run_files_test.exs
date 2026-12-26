defmodule Archeto.Worker.ReviewGateFixRoundRunFilesTest do
  @moduledoc """
  bd-93ff21: a ReviewGate fix round launched into a worktree that lost its
  gitignored per-run files (`git clean -x`, a fresh checkout during a rebase)
  gets them back before the agent starts, and a fix-round agent that dies at
  startup is a spawn failure, never "the fix round produced no changes".
  """

  use Archeto.DataCase, async: false

  import Archeto.LifecycleFixtures, only: [put_state!: 2]

  alias Archeto.Attachments
  alias Archeto.Messages.Message
  alias Archeto.ProcessTeardown
  alias Archeto.Tasks.{Issue, Workspace}
  alias Archeto.Worker
  alias Archeto.Worker.ReviewGate

  @reviewer Path.expand("../../fixtures/review_reject_once.sh", __DIR__)
  @teardown_ms 15_000

  defp git(args, repo), do: System.cmd("git", ["-C", repo | args], stderr_to_stdout: true)

  setup do
    tmp = Path.join(System.tmp_dir!(), "rg-runfiles-#{System.unique_integer([:positive])}")
    repo = Path.join(tmp, "repo")
    bare = Path.join(tmp, "origin.git")
    File.mkdir_p!(repo)
    on_exit(fn -> File.rm_rf!(tmp) end)

    {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", repo])
    {_, 0} = git(["config", "user.email", "repo@example.com"], repo)
    {_, 0} = git(["config", "user.name", "Repo"], repo)
    {_, 0} = git(["config", "commit.gpgsign", "false"], repo)
    File.write!(Path.join(repo, "README.md"), "seed\n")
    {_, 0} = git(["add", "README.md"], repo)
    {_, 0} = git(["commit", "-q", "-m", "seed"], repo)
    {_, 0} = System.cmd("git", ["clone", "--bare", "-q", repo, bare])
    {_, 0} = git(["remote", "add", "origin", bare], repo)
    {_, 0} = git(["fetch", "-q", "origin"], repo)
    {_, 0} = git(["checkout", "-q", "-b", "feature/run-files"], repo)
    File.write!(Path.join(repo, "feature.txt"), "worker work\n")
    {_, 0} = git(["add", "feature.txt"], repo)
    {_, 0} = git(["commit", "-q", "-m", "feature work"], repo)

    put_app_env(:archeto, :worktree_root, Path.join(tmp, "worktrees"))
    put_app_env(:archeto, :repo_paths, %{"trib/repo" => repo})

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "rg-runfiles-#{System.unique_integer([:positive])}",
        prefix: "rf",
        config: %{"review" => %{"required" => true}}
      })

    {:ok, task} =
      Ash.create(Issue, %{title: "run files", workspace_id: ws.id, issue_type: :feature})

    %{tmp: tmp, repo: repo, ws: ws, task: put_state!(task, :active)}
  end

  test "the fix round's agent finds a valid MCP config and the run files regenerated",
       %{tmp: tmp, repo: repo, ws: ws, task: task} do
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
        root: Path.join(tmp, "attachments")
      )
    )

    {:ok, _} =
      Attachments.create(task, %{data: "spec\n", filename: "spec.txt"}, source: "worker")

    # What the first dispatch wrote, then what `git clean -x` took away.
    File.write!(Path.join(repo, ".mcp.json"), "{}")
    File.mkdir_p!(Path.join(repo, ".arbiter/attachments"))
    File.rm!(Path.join(repo, ".mcp.json"))
    File.rm_rf!(Path.join(repo, ".arbiter"))

    record = Path.join(tmp, "record")
    File.mkdir_p!(record)
    stub_claude(tmp, record)

    start_gate_run(ws, task, repo, [])

    wait_until(fn -> File.exists?(Path.join(record, "done")) end, 20_000)

    assert %{"mcpServers" => %{"archeto" => %{"headers" => %{"Authorization" => "Bearer " <> _}}}} =
             record |> Path.join("mcp.json") |> File.read!() |> Jason.decode!()

    assert File.read!(Path.join(record, "spec.txt")) == "spec\n"
  end

  test "a fix round whose agent dies at startup is a spawn failure, not \"no changes\"",
       %{tmp: tmp, repo: repo, ws: ws, task: task} do
    broken = Path.join(tmp, "broken-implementer.sh")

    File.write!(broken, """
    #!/bin/sh
    echo "Error: Invalid MCP configuration:" >&2
    echo "MCP config file not found: /nowhere/.mcp.json" >&2
    exit 1
    """)

    File.chmod!(broken, 0o755)

    author = start_gate_run(ws, task, repo, revise_command: [broken])

    wait_until(fn -> match?(%{state: :finished}, Worker.state(author)) end, 30_000)

    issue = Ash.get!(Issue, task.id)
    assert issue.attention_cause != :commit_gate_no_changes

    assert [escalation] =
             "admiral"
             |> Message.inbox(workspace_id: ws.id)
             |> Enum.filter(&(&1.directive_ref == task.id))

    assert escalation.body =~ "MCP config file not found"
    refute escalation.body =~ ReviewGate.commit_gate_no_changes_marker()
  end

  # ---- helpers -------------------------------------------------------------

  # A `claude` that records what the worktree held when it started.
  defp stub_claude(tmp, record) do
    dir = Path.join(tmp, "stub-bin")
    File.mkdir_p!(dir)
    path = Path.join(dir, "claude")

    File.write!(path, """
    #!/bin/sh
    while [ $# -gt 0 ]; do
      [ "$1" = "--mcp-config" ] && cp "$2" "#{record}/mcp.json"
      shift
    done
    cp .arbiter/attachments/spec.txt "#{record}/spec.txt"
    touch "#{record}/done"
    echo "arb done"
    exit 0
    """)

    File.chmod!(path, 0o755)
    old = System.get_env("PATH") || ""
    System.put_env("PATH", "#{dir}:#{old}")
    on_exit(fn -> System.put_env("PATH", old) end)
  end

  defp start_gate_run(ws, task, repo, extra) do
    meta =
      Map.merge(
        %{
          branch: "feature/run-files",
          repo_path: repo,
          target_branch: "main",
          merge_title: "Merge #{task.id}",
          review_required: true,
          review_rounds: 2,
          worktree_path: repo,
          review_command: [@reviewer],
          review_timeout_ms: 30_000
        },
        Map.new(extra)
      )

    {:ok, pid} =
      Worker.start(task_id: task.id, repo: "trib/repo", workspace_id: ws.id, meta: meta)

    on_exit(fn -> stop_review_tree(pid, task.id) end)
    :ok = Worker.advance(pid, :claude)
    send(pid, {:__claude_session_done__, "arb done"})
    pid
  end

  defp wait_until(fun, timeout) do
    deadline = System.monotonic_time(:millisecond) + Archeto.Test.Timing.scale(timeout)
    do_wait(fun, deadline)
  end

  defp do_wait(fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("condition not met within timeout")

      true ->
        Process.sleep(25)
        do_wait(fun, deadline)
    end
  end

  # The gate first, so it launches no further pass; then the author and the passes.
  defp stop_review_tree(author, task_id) do
    state =
      try do
        Worker.state(author)
      catch
        :exit, _ -> :no_author
      end

    with %{meta: %{review_gate_pid: gate}} when is_pid(gate) <- state do
      :ok = ProcessTeardown.stop(gate, @teardown_ms)
    end

    :ok = ProcessTeardown.stop_child(Archeto.Worker.Supervisor, author, @teardown_ms)
    prefix = ReviewGate.reviewer_task_id(task_id)

    for {key, pass} <- Worker.Registry.all(), String.starts_with?(key, prefix) do
      :ok = ProcessTeardown.stop_child(Archeto.Worker.Supervisor, pass, @teardown_ms)
    end
  end
end
