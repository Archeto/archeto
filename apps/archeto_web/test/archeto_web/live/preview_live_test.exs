defmodule ArchetoWeb.PreviewLiveTest do
  @moduledoc "The Preview button, state panel and global list on the dashboard."
  use ArchetoWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Archeto.Preview
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.Workspace
  alias Archeto.Test.GitFixture
  alias Archeto.Worker
  alias Archeto.Worker.BranchNamer
  alias Archeto.Worker.Worktree

  @server ~S"""
  use IO::Socket::INET; $| = 1;
  my $s = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => $ENV{PORT},
    Listen => 5, ReuseAddr => 1) or die "bind: $!";
  while (my $c = $s->accept) { my $r = <$c>; print $c "HTTP/1.0 200 OK\r\nContent-Length: 3\r\n\r\nok\n"; close $c }
  """

  setup do
    fx = GitFixture.origin_and_clone()

    prior =
      for key <- [:preview_root, :worktree_root], do: {key, Application.get_env(:archeto, key)}

    Application.put_env(:archeto, :preview_root, Path.join(fx.root, "previews"))
    Application.put_env(:archeto, :worktree_root, Path.join(fx.root, "worktrees"))

    on_exit(fn ->
      # Stop any runner processes without querying Archeto.Repo: if a LiveView
      # teardown dropped the shared sandbox owner, the pool is back in :manual
      # mode and Preview.list() would raise OwnershipError. DB rows roll back
      # with the sandbox transaction.
      Archeto.DataCase.stop_dynamic_supervisor_children(Archeto.Preview.Supervisor)

      Enum.each(prior, fn
        {k, nil} -> Application.delete_env(:archeto, k)
        {k, v} -> Application.put_env(:archeto, k, v)
      end)
    end)

    script = Path.join(fx.root, "server.pl")
    File.write!(script, @server)
    base = 33_000 + rem(System.unique_integer([:positive]), 90) * 10
    {:ok, Map.merge(fx, %{script: script, base: base})}
  end

  defp setup_ticket(ctx, command, preview_extra \\ %{}, opts \\ []) do
    preview =
      Map.merge(
        %{
          "command" => command,
          "ready_timeout" => 20,
          "port_range" => "#{ctx.base}-#{ctx.base + 9}"
        },
        preview_extra
      )

    ws =
      Ash.create!(Workspace, %{
        name: "preview-live-#{System.unique_integer([:positive])}",
        config: %{
          "repo_paths" => %{"app" => ctx.clone, "bare" => ctx.clone},
          "worker" => %{"repos" => %{"app" => %{"preview" => preview}}}
        }
      })

    issue = Ash.create!(Issue, %{title: "live preview", workspace_id: ws.id, repo: "app"})

    if Keyword.get(opts, :worktree, true) do
      branch = BranchNamer.derive(issue)
      path = Worktree.worktree_path(branch)
      File.mkdir_p!(Path.dirname(path))
      GitFixture.git!(ctx.clone, ["worktree", "add", "-q", "-b", branch, path])
    end

    {ws, issue}
  end

  # The ticket page loads its body in two async waves (header, then per-panel).
  defp mount_task(conn, issue) do
    {:ok, view, _html} = live(conn, ~p"/tasks/#{issue.id}")
    render_async_settled(view, ArchetoWeb.Test.Timing.scale(15_000))
    view
  end

  # Stop whatever is left and let the page see it, so nothing broadcasts to a
  # LiveView while the test's sandbox is being torn down.
  defp settle(view) do
    Enum.each(Preview.list(), &Preview.stop(&1.task_id))
    _ = render(view)
    render_async(view, ArchetoWeb.Test.Timing.scale(15_000))
    :ok
  end

  defp eventually(view, selector, tries \\ 100) do
    cond do
      has_element?(view, selector) -> :ok
      tries == 0 -> flunk("#{selector} never appeared:\n#{render(view)}")
      true -> Process.sleep(100) && eventually(view, selector, tries - 1)
    end
  end

  test "Preview button starts the preview; URL shown when running; Stop clears it",
       %{conn: conn} = ctx do
    {_ws, issue} = setup_ticket(ctx, "perl #{ctx.script}")
    view = mount_task(conn, issue)

    assert has_element?(view, "#panel-preview #preview-start-btn")
    refute has_element?(view, "#preview-url")

    view |> element("#preview-start-btn") |> render_click()
    eventually(view, "#preview-url")

    assert %{row: %{port: port, url: url}} = Preview.overview(issue.id)
    assert has_element?(view, ~s|#preview-url[href="#{url}"]|)
    assert has_element?(view, "#preview-stop-btn")
    refute has_element?(view, "#preview-start-btn")
    assert Preview.Leases.held_ports() == [port]

    view |> element("#preview-stop-btn") |> render_click()
    eventually(view, "#preview-start-btn")
    refute has_element?(view, "#preview-url")
    assert Preview.Leases.port_free?(port)
    settle(view)
  end

  test "a failed start shows the error and a log tail, with Retry", %{conn: conn} = ctx do
    {_ws, issue} = setup_ticket(ctx, "echo kaboom-from-the-app; exit 2")
    view = mount_task(conn, issue)

    view |> element("#preview-start-btn") |> render_click()
    eventually(view, "#preview-error")

    assert render(view) =~ "status 2"
    assert has_element?(view, "#preview-log-tail", "kaboom-from-the-app")
    assert has_element?(view, "#preview-start-btn")
    settle(view)
  end

  test "an unconfigured repo shows how to configure it, with no button", %{conn: conn} = ctx do
    {ws, _} = setup_ticket(ctx, "true")
    other = Ash.create!(Issue, %{title: "no cfg", workspace_id: ws.id, repo: "bare"})
    view = mount_task(conn, other)

    assert has_element?(view, "#preview-unconfigured")
    refute has_element?(view, "#preview-start-btn")
  end

  test "backlog and queued tickets with no branch, worktree, or PR show no Preview start button",
       %{conn: conn} = ctx do
    {ws, backlog} = setup_ticket(ctx, "perl #{ctx.script}", %{}, worktree: false)
    view = mount_task(conn, backlog)

    refute has_element?(view, "#preview-start-btn")
    assert has_element?(view, "#preview-no-work")

    queued =
      Ash.create!(Issue, %{
        title: "queued no work",
        workspace_id: ws.id,
        repo: "app",
        acceptance: "- works"
      })
      |> Ash.update!(action: :promote_to_ready)

    assert queued.state == :queued
    q_view = mount_task(conn, queued)
    refute has_element?(q_view, "#preview-start-btn")
    assert has_element?(q_view, "#preview-no-work")
  end

  test "a ticket with a pushed branch or PR shows the Preview start button",
       %{conn: conn} = ctx do
    {ws, pushed} = setup_ticket(ctx, "perl #{ctx.script}", %{}, worktree: false)
    branch = BranchNamer.derive(pushed)
    GitFixture.git!(ctx.clone, ["checkout", "-q", "-b", branch])
    GitFixture.commit!(ctx.clone, %{"pushed.txt" => "yes\n"}, "pushed")
    GitFixture.git!(ctx.clone, ["push", "-q", "origin", branch])
    GitFixture.git!(ctx.clone, ["checkout", "-q", "main"])
    GitFixture.git!(ctx.clone, ["branch", "-q", "-D", branch])

    view = mount_task(conn, pushed)
    assert has_element?(view, "#panel-preview #preview-start-btn")

    with_pr =
      Ash.create!(Issue, %{title: "with pr", workspace_id: ws.id, repo: "app"})
      |> Ash.update!(%{pr_ref: "77"})

    pr_view = mount_task(conn, with_pr)
    assert has_element?(pr_view, "#panel-preview #preview-start-btn")
  end

  test "an existing running or failed preview row still renders with its controls in any ticket state",
       %{conn: conn} = ctx do
    {_ws, issue} = setup_ticket(ctx, "perl #{ctx.script}")
    assert {:ok, %{status: "running"}} = Preview.start(issue.id, wait: true, timeout: 30_000)

    # Even if the worktree is gone and the ticket is back in backlog, the running row still renders.
    File.rm_rf!(issue |> BranchNamer.derive() |> Worktree.worktree_path())
    GitFixture.git!(ctx.clone, ["worktree", "prune"])
    assert issue.state == :backlog

    view = mount_task(conn, issue)
    assert has_element?(view, "#preview-url")
    assert has_element?(view, "#preview-stop-btn")
    settle(view)

    # Failed preview row on a ticket with no remaining worktree/branch/PR still renders Retry + Dismiss.
    {_ws2, failed_issue} = setup_ticket(ctx, "echo fail-log; exit 2")

    assert {:ok, %{status: "failed"}} =
             Preview.start(failed_issue.id, wait: true, timeout: 30_000)

    File.rm_rf!(failed_issue |> BranchNamer.derive() |> Worktree.worktree_path())
    GitFixture.git!(ctx.clone, ["worktree", "prune"])

    f_view = mount_task(conn, failed_issue)
    assert has_element?(f_view, "#preview-error")
    assert has_element?(f_view, "#preview-log-tail", "fail-log")
    assert has_element?(f_view, "#preview-start-btn")
    assert has_element?(f_view, "#preview-dismiss-btn")

    f_view |> element("#preview-dismiss-btn") |> render_click()
    eventually(f_view, "#preview-no-work")
    refute has_element?(f_view, "#preview-start-btn")
    settle(f_view)
  end

  test "a start refused by the server says why on the page", %{conn: conn} = ctx do
    {_ws, issue} = setup_ticket(ctx, "perl #{ctx.script}")
    view = mount_task(conn, issue)

    # Worktree disappears after mount before the user clicks Start.
    File.rm_rf!(issue |> BranchNamer.derive() |> Worktree.worktree_path())
    GitFixture.git!(ctx.clone, ["worktree", "prune"])

    view |> element("#preview-start-btn") |> render_click()
    eventually(view, "#preview-start-error")
    assert render(view) =~ "no work to preview"
    settle(view)
  end

  test "the worker page hides the preview strip when there is no work, and keeps it for work or an existing row",
       %{conn: conn} = ctx do
    {_ws, bare} = setup_ticket(ctx, "perl #{ctx.script}", %{}, worktree: false)
    {:ok, _} = Worker.start(task_id: bare.id, repo: "app")

    {:ok, bare_view, _html} = live(conn, ~p"/workers/#{bare.id}")
    render_async(bare_view, ArchetoWeb.Test.Timing.scale(15_000))
    refute has_element?(bare_view, "#worker-preview-strip")

    {_ws2, wt_issue} = setup_ticket(ctx, "perl #{ctx.script}")
    {:ok, _} = Worker.start(task_id: wt_issue.id, repo: "app")

    {:ok, wt_view, _html} = live(conn, ~p"/workers/#{wt_issue.id}")
    render_async(wt_view, ArchetoWeb.Test.Timing.scale(15_000))
    assert has_element?(wt_view, "#worker-preview-strip #preview-start-btn")

    assert {:ok, %{status: "running"}} = Preview.start(wt_issue.id, wait: true, timeout: 30_000)
    File.rm_rf!(wt_issue |> BranchNamer.derive() |> Worktree.worktree_path())
    GitFixture.git!(ctx.clone, ["worktree", "prune"])

    {:ok, row_view, _html} = live(conn, ~p"/workers/#{wt_issue.id}")
    render_async(row_view, ArchetoWeb.Test.Timing.scale(15_000))
    assert has_element?(row_view, "#worker-preview-strip #preview-url")
    assert has_element?(row_view, "#worker-preview-strip #preview-stop-btn")

    Worker.stop(bare.id)
    Worker.stop(wt_issue.id)
    settle(row_view)
  end

  test "an open ticket page shows #preview-start-btn once work starts via worker or task lifecycle",
       %{conn: conn} = ctx do
    {ws, issue} = setup_ticket(ctx, "perl #{ctx.script}", %{}, worktree: false)
    view = mount_task(conn, issue)

    assert has_element?(view, "#preview-no-work")
    refute has_element?(view, "#preview-start-btn")

    branch = BranchNamer.derive(issue)
    path = Worktree.worktree_path(branch)
    File.mkdir_p!(Path.dirname(path))
    GitFixture.git!(ctx.clone, ["worktree", "add", "-q", "-b", branch, path])

    send(view.pid, {:worker_lifecycle, :started, %{task_id: "#{issue.id}#impl"}})
    eventually(view, "#panel-preview #preview-start-btn")

    other = Ash.create!(Issue, %{title: "open pr later", workspace_id: ws.id, repo: "app"})
    other_view = mount_task(conn, other)
    assert has_element?(other_view, "#preview-no-work")
    refute has_element?(other_view, "#preview-start-btn")

    updated = Ash.update!(other, %{pr_ref: "88"})
    send(other_view.pid, {:task_lifecycle, :updated, updated})
    eventually(other_view, "#panel-preview #preview-start-btn")
  end

  test "an open worker page reveals #worker-preview-strip once work starts",
       %{conn: conn} = ctx do
    {_ws, bare} = setup_ticket(ctx, "perl #{ctx.script}", %{}, worktree: false)
    {:ok, _} = Worker.start(task_id: bare.id, repo: "app")

    {:ok, view, _html} = live(conn, ~p"/workers/#{bare.id}")
    render_async(view, ArchetoWeb.Test.Timing.scale(15_000))
    refute has_element?(view, "#worker-preview-strip")

    branch = BranchNamer.derive(bare)
    path = Worktree.worktree_path(branch)
    File.mkdir_p!(Path.dirname(path))
    GitFixture.git!(ctx.clone, ["worktree", "add", "-q", "-b", branch, path])

    send(view.pid, {:worker_lifecycle, :started, %{task_id: bare.id}})
    eventually(view, "#worker-preview-strip #preview-start-btn")

    Worker.stop(bare.id)
    settle(view)
  end

  test "the global list on /workers shows running previews with a Stop button",
       %{conn: conn} = ctx do
    {_ws, issue} = setup_ticket(ctx, "perl #{ctx.script}")
    {:ok, view, _html} = live(conn, ~p"/workers")
    refute has_element?(view, "#panel-previews")

    assert {:ok, %{status: "running"}} = Preview.start(issue.id, wait: true, timeout: 30_000)
    eventually(view, "#panel-previews")
    assert has_element?(view, "#preview-row-app-#{issue.id}")

    view |> element("#preview-stop-app-#{issue.id}") |> render_click()
    eventually(view, "#panel-previews", 0) |> then(fn _ -> :ok end) |> then(fn _ -> :ok end)
    gone(view, "#panel-previews")
    assert Preview.list() == []
    settle(view)
  end

  defp gone(view, selector, tries \\ 100) do
    cond do
      not has_element?(view, selector) -> :ok
      tries == 0 -> flunk("#{selector} never went away")
      true -> Process.sleep(100) && gone(view, selector, tries - 1)
    end
  end
end
