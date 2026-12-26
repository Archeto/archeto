defmodule Archeto.Screenshots.CaptureStatsTest do
  @moduledoc "bd-utkc2j: capture listing and per-repo summary, and the MCP tools over them."
  use Archeto.DataCase, async: false

  alias Archeto.Attachments.Attachment
  alias Archeto.MCP.Catalog
  alias Archeto.MCP.Scope
  alias Archeto.Screenshots.CaptureRecord
  alias Archeto.Screenshots.CaptureStats
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.Workspace

  setup do
    ws = workspace()
    a = ticket(ws, "org/a")
    b = ticket(ws, "org/b")

    delivered = capture(a, "captured", head_sha: "h1", pair_count: 2)
    attachment(a, "h1", "arbiter-capture")
    attachment(a, "h1", "arbiter-capture")

    # Captured but nothing reached the ticket; a worker's own attach does not count.
    undelivered = capture(a, "captured", head_sha: "h2", pair_count: 1)
    attachment(a, "h2", "worker")

    capture(a, "failed", failure_code: "boot_failed", reason: "no boot")
    capture(a, "failed", failure_code: "boot_failed", reason: "no boot again")
    capture(a, "failed", failure_code: "shot_failed", reason: "timeout")
    capture(a, "skipped", reason: "plan_skip: nothing visible: really")
    capture(a, "skipped", reason: "no_ui_paths")
    capture(a, "running")
    capture(a, "superseded", reason: "a newer head arrived (abc)")
    capture(b, "skipped", reason: "no_sandbox: none")
    old = capture(b, "captured", head_sha: "h9", age_days: 10)

    %{ws: ws, a: a, b: b, delivered: delivered, undelivered: undelivered, old: old}
  end

  defp workspace do
    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "cap-#{System.unique_integer([:positive])}",
        prefix: "cp",
        config: %{"repo_paths" => %{"org/a" => "/nonexistent/a", "org/b" => "/nonexistent/b"}}
      })

    ws
  end

  defp ticket(ws, repo) do
    {:ok, issue} =
      Ash.create(Issue, %{title: "t", workspace_id: ws.id, repo: repo, acceptance: "- ok"})

    issue
  end

  defp capture(issue, state, attrs \\ []) do
    {age, attrs} = Keyword.pop(attrs, :age_days, 0)
    at = DateTime.add(DateTime.utc_now(), -age * 86_400, :second)

    Repo.insert!(
      struct(
        CaptureRecord,
        Keyword.merge(
          [
            task_id: issue.id,
            workspace_id: issue.workspace_id,
            head_sha: "h-#{System.unique_integer([:positive])}",
            base_sha: "base",
            config_hash: "cfg",
            state: state,
            inserted_at: at,
            updated_at: at
          ],
          attrs
        )
      )
    )
  end

  defp attachment(issue, head_sha, source) do
    Repo.insert!(%Attachment{
      task_id: issue.id,
      workspace_id: issue.workspace_id,
      filename: "a.png",
      content_type: "image/png",
      byte_size: 1,
      sha256: "s",
      source: source,
      head_sha: head_sha
    })
  end

  defp repo_row(report, repo), do: Enum.find(report.repos, &(&1.repo == repo))

  describe "summary/1" do
    test "counts captured, failed by code and stage, skipped by kind and delivered per repo" do
      report = CaptureStats.summary(days: 7)

      assert report.days == 7
      assert Enum.map(report.repos, & &1.repo) == ["org/a", "org/b"]

      assert repo_row(report, "org/a") == %{
               repo: "org/a",
               captured: 2,
               delivered: 1,
               failed: 3,
               failures: [
                 %{code: "boot_failed", stage: nil, count: 2},
                 %{code: "shot_failed", stage: nil, count: 1}
               ],
               skipped: 2,
               skipped_by_kind: %{"no_ui_paths" => 1, "plan_skip" => 1}
             }

      assert %{captured: 0, failed: 0, skipped: 1, skipped_by_kind: %{"no_sandbox" => 1}} =
               repo_row(report, "org/b")
    end

    test "the day window bounds what is counted" do
      assert %{captured: 1} = CaptureStats.summary(days: 30) |> repo_row("org/b")
    end

    test "narrows by repo and workspace" do
      assert [%{repo: "org/b"}] = CaptureStats.summary(days: 7, repo: "org/b").repos
      assert CaptureStats.summary(days: 7, workspace_id: Ecto.UUID.generate()).repos == []
    end
  end

  describe "list/1" do
    test "lists records newest first with repo, skip kind and attachment count", ctx do
      report = CaptureStats.list(days: 7)

      assert report.count == 10
      by_id = Map.new(report.captures, &{&1.id, &1})

      assert %{repo: "org/a", state: "captured", attachments: 2, delivered: true} =
               by_id[ctx.delivered.id]

      assert %{attachments: 0, delivered: false} = by_id[ctx.undelivered.id]
      refute Map.has_key?(by_id, ctx.old.id)

      kinds = report.captures |> Enum.map(& &1.skip_kind) |> Enum.reject(&is_nil/1)
      assert Enum.sort(kinds) == ["no_sandbox", "no_ui_paths", "plan_skip"]

      stamps = Enum.map(report.captures, & &1.inserted_at)
      assert stamps == Enum.sort(stamps, {:desc, DateTime})
    end

    test "filters by task, state, repo and limit", ctx do
      assert CaptureStats.list(days: 7, task_id: ctx.b.id).count == 1
      assert CaptureStats.list(days: 7, state: "failed").count == 3
      assert CaptureStats.list(days: 7, repo: "org/b").count == 1
      assert CaptureStats.list(days: 7, limit: 2).count == 2
    end
  end

  describe "parse/1" do
    test "defaults and coerces the string params every surface passes" do
      assert {:ok, opts} = CaptureStats.parse(%{})
      assert opts[:days] == 7
      assert opts[:limit] == 100

      assert {:ok, opts} = CaptureStats.parse(%{"days" => "30", "limit" => 5, "repo" => "org/a"})
      assert {opts[:days], opts[:limit], opts[:repo]} == {30, 5, "org/a"}
    end

    test "refuses junk" do
      for args <- [
            %{"days" => "0"},
            %{"days" => "x"},
            %{"limit" => "-1"},
            %{"state" => "bogus"},
            %{"repo" => ["a"]}
          ] do
        assert {:error, {:invalid, _}} = CaptureStats.parse(args), inspect(args)
      end
    end
  end

  describe "MCP tools" do
    test "return the module's reports, scoped to the named workspace", ctx do
      scope = %Scope{tier: :coordinator, can_dispatch: true}

      assert {:ok, summary} =
               Catalog.call(scope, "screenshot_captures_summary", %{
                 "days" => 7,
                 "workspace" => ctx.ws.name
               })

      assert summary.workspace_id == ctx.ws.id
      assert summary.repos == CaptureStats.summary(days: 7).repos

      assert {:ok, list} =
               Catalog.call(scope, "screenshot_captures_list", %{"state" => "captured"})

      assert list.count == 2
    end

    test "are not offered to a worker" do
      worker = %Scope{tier: :worker, task_id: "bd-x", workspace_id: "w"}
      assert {:rpc_error, -32003, _} = Catalog.call(worker, "screenshot_captures_list", %{})
    end
  end
end
