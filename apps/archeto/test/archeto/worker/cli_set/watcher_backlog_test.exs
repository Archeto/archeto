defmodule Archeto.Worker.CliSet.WatcherBacklogTest do
  @moduledoc """
  bd-0bywqw: the republish pass covers only the worktrees a run still needs an image for.
  After a restart the ledger holds an entry per worktree ever run, and republishing all of
  them (about 45s each) took an hour.
  """
  use Archeto.DataCase, async: false

  import Archeto.LifecycleFixtures, only: [put_state!: 2]

  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.Workspace
  alias Archeto.Worker.BranchNamer
  alias Archeto.Worker.CliSet.Watcher
  alias Archeto.Worker.CliSetFixture
  alias Archeto.Worker.HeldResume
  alias Archeto.Worker.Image.PublishLedger
  alias Archeto.Worker.Worktree
  alias Archeto.Workers.Run

  @moduletag :tmp_dir

  @now ~U[2026-12-23 09:12:00Z]

  setup %{tmp_dir: tmp} do
    put_app_env(:archeto, :worktree_root, Path.join(tmp, "worktrees"))

    n = System.unique_integer([:positive])
    {:ok, ws} = Ash.create(Workspace, %{name: "backlog-#{n}", prefix: "bk#{n}", config: %{}})

    ledger = Path.join(tmp, "ledger.term")
    test = self()

    opts = [
      name: nil,
      enabled: true,
      interval_ms: :infinity,
      boot_delay_ms: :infinity,
      ledger: ledger,
      now: @now,
      cli_opts: CliSetFixture.put(Path.join(tmp, "cli")),
      publish: fn ctx ->
        send(test, {:published, ctx.repo_path})
        {:ok, %{ref: "r"}}
      end
    ]

    {:ok, ws: ws, ledger: ledger, opts: opts}
  end

  defp ticket!(ws, title) do
    {:ok, issue} =
      Ash.create(Issue, %{title: title, workspace_id: ws.id, acceptance: "- backlog fixture"})

    issue
  end

  defp run!(issue, state) do
    attrs = %{
      task_id: issue.id,
      base_task_id: issue.id,
      repo: "arbiter",
      kind: :implement,
      state: state,
      started_at: DateTime.utc_now()
    }

    attrs = if state == :finished, do: Map.put(attrs, :outcome, :succeeded), else: attrs
    Ash.create!(Run, attrs)
  end

  # A checkout on disk, with the publish ledger entry a run in it left behind.
  defp checkout!(ledger, path) do
    File.mkdir_p!(path)
    PublishLedger.record(%{repo: "arbiter", repo_path: path}, ledger: ledger, now: @now)
    path
  end

  defp worktree!(ledger, issue),
    do: checkout!(ledger, issue |> BranchNamer.derive() |> Worktree.worktree_path())

  defp published(acc \\ []) do
    receive do
      {:published, path} -> published([path | acc])
    after
      0 -> Enum.sort(acc)
    end
  end

  test "on boot, republishes only the main checkout and worktrees with a live or queued run", %{
    ws: ws,
    ledger: ledger,
    opts: opts,
    tmp_dir: tmp
  } do
    main = checkout!(ledger, Path.join(tmp, "main-checkout"))

    queued = ws |> ticket!("queued") |> put_state!(:queued)

    working = ws |> ticket!("working") |> put_state!(:active)
    run!(working, :working)

    reviewing = ws |> ticket!("in merge queue with a fix pass") |> put_state!(:merging)
    run!(reviewing, :starting)

    held = ws |> ticket!("resume held for capacity") |> put_state!(:active)
    run!(held, :finished)
    HeldResume.mark(held.id, :resume_session)

    closed = ws |> ticket!("closed") |> put_state!(:closed)
    run!(closed, :finished)

    verifying = ws |> ticket!("merged, awaiting verification") |> put_state!(:verifying)
    merging = ws |> ticket!("in merge queue, no run") |> put_state!(:merging)

    idle = ws |> ticket!("active, run over") |> put_state!(:active)
    run!(idle, :finished)

    needed = for issue <- [queued, working, reviewing, held], do: worktree!(ledger, issue)
    for issue <- [closed, verifying, merging, idle], do: worktree!(ledger, issue)
    # A review checkout nobody's ticket names.
    checkout!(ledger, Path.join(Path.join(tmp, "worktrees"), "gate-review-abc123-1"))

    pid = start_supervised!({Watcher, Keyword.put(opts, :boot_delay_ms, 0)})

    for path <- [main | needed], do: assert_receive({:published, ^path}, 5_000)
    _ = :sys.get_state(pid)
    assert published() == []

    # The pass is complete: the skipped worktrees do not keep it open.
    assert Watcher.run_now(pid) == :unchanged
  end

  test "logs the backlog size when the pass starts and when it completes", %{
    ws: ws,
    ledger: ledger,
    opts: opts
  } do
    Logger.put_module_level(Watcher, :info)
    on_exit(fn -> Logger.delete_module_level(Watcher) end)

    live = ws |> ticket!("live") |> put_state!(:active)
    run!(live, :working)
    worktree!(ledger, live)
    worktree!(ledger, ws |> ticket!("done") |> put_state!(:closed))

    pid = start_supervised!({Watcher, opts})

    log = ExUnit.CaptureLog.capture_log(fn -> Watcher.run_now(pid) end)

    assert log =~ "queued 1 republish (skipped 1 worktree with no live or queued run)"
    assert log =~ "republish pass complete: 1 queued, 1 succeeded, 0 not done"
  end

  test "a retry is dropped once its ticket no longer needs the image", %{
    ws: ws,
    ledger: ledger,
    opts: opts,
    tmp_dir: tmp
  } do
    # The main checkout stays needed, and succeeds, while the worktree keeps failing.
    main = checkout!(ledger, Path.join(tmp, "main-checkout"))
    issue = ws |> ticket!("closes while retrying") |> put_state!(:active)
    run = run!(issue, :working)
    path = worktree!(ledger, issue)

    opts =
      Keyword.merge(opts,
        retry_schedule_ms: :infinity,
        publish: fn
          %{repo_path: ^main} -> {:ok, %{ref: "r"}}
          _ctx -> {:error, %Req.TransportError{reason: :nxdomain}}
        end
      )

    pid = start_supervised!({Watcher, opts})

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:republished, [_, _]} = Watcher.run_now(pid)
    end)

    assert %{retries: retries, last_hash: nil} = Watcher.status(pid)
    assert Map.keys(retries) == [{"arbiter", path}]

    Ash.update!(run, %{state: :finished, outcome: :succeeded})
    put_state!(issue, :closed)

    assert {:republished, []} = Watcher.run_now(pid)
    assert %{retries: retries, failed: failed, last_hash: hash} = Watcher.status(pid)
    assert retries == %{}
    assert failed == %{}
    assert is_binary(hash)
    assert Watcher.run_now(pid) == :unchanged
  end

  defp open_notices do
    Archeto.Messages.Mailbox.list(to_ref: "coordinator", state: :unread)
    |> Enum.filter(&(&1.subject =~ "CLI set image republish failed"))
  end

  defp close!(issue, run) do
    Ash.update!(run, %{state: :finished, outcome: :succeeded})
    put_state!(issue, :closed)
  end

  defp denied, do: {:error, {:push_failed, "ghcr.io/org/arbiter/worker:t", 1, "unauthorized"}}

  test "dropping a failure clears its coordinator notice", %{
    ws: ws,
    ledger: ledger,
    opts: opts
  } do
    issue = ws |> ticket!("closes after a permanent failure") |> put_state!(:active)
    run = run!(issue, :working)
    worktree!(ledger, issue)

    pid = start_supervised!({Watcher, Keyword.put(opts, :publish, fn _ -> denied() end)})

    ExUnit.CaptureLog.capture_log(fn -> Watcher.run_now(pid) end)
    assert [_] = open_notices()

    close!(issue, run)
    assert {:republished, []} = Watcher.run_now(pid)
    assert open_notices() == []
  end

  test "a notice is cleared when its ticket closes across a CLI bump", %{
    ws: ws,
    ledger: ledger,
    opts: opts,
    tmp_dir: tmp
  } do
    issue = ws |> ticket!("closes before the next set") |> put_state!(:active)
    run = run!(issue, :working)
    worktree!(ledger, issue)

    pid = start_supervised!({Watcher, Keyword.put(opts, :publish, fn _ -> denied() end)})

    ExUnit.CaptureLog.capture_log(fn -> Watcher.run_now(pid) end)
    assert [_] = open_notices()

    close!(issue, run)
    bumped = CliSetFixture.put(Path.join(tmp, "cli-bumped"), claude: "2.1.311")
    :sys.replace_state(pid, &put_in(&1.opts[:cli_opts], bumped))

    assert {:republished, []} = Watcher.run_now(pid)
    assert open_notices() == []
  end

  test "a shared notice stays while any worktree behind it still fails", %{
    ws: ws,
    ledger: ledger,
    opts: opts
  } do
    first = ws |> ticket!("recovers") |> put_state!(:active)
    run!(first, :working)
    first_path = worktree!(ledger, first)
    second = ws |> ticket!("keeps failing, then closes") |> put_state!(:active)
    second_run = run!(second, :working)
    worktree!(ledger, second)

    recovered = :atomics.new(1, [])

    publish = fn ctx ->
      if ctx.repo_path == first_path and :atomics.get(recovered, 1) == 1,
        do: {:ok, %{ref: "r"}},
        else: {:error, {:push_failed, "ghcr.io/org/arbiter/worker:t", 1, "i/o timeout"}}
    end

    opts = Keyword.merge(opts, publish: publish, retry_schedule_ms: :infinity)
    pid = start_supervised!({Watcher, opts})

    ExUnit.CaptureLog.capture_log(fn ->
      for _ <- 1..3, do: Watcher.run_now(pid)
      assert [_] = open_notices()

      :atomics.put(recovered, 1, 1)
      Watcher.run_now(pid)
    end)

    assert [_] = open_notices()

    close!(second, second_run)
    ExUnit.CaptureLog.capture_log(fn -> Watcher.run_now(pid) end)
    assert open_notices() == []
  end
end
