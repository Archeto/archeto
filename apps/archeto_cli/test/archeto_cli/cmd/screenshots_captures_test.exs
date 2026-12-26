defmodule ArchetoCli.Cmd.ScreenshotsCapturesTest do
  @moduledoc "bd-utkc2j: `archeto screenshots list|stats`."
  use ArchetoCli.CliCase, async: false

  alias ArchetoCli.Cmd.Screenshots

  @summary %{
    "days" => 7,
    "since" => "2026-12-19T00:00:00Z",
    "workspace_id" => nil,
    "repos" => [
      %{
        "repo" => "org/a",
        "captured" => 4,
        "delivered" => 3,
        "failed" => 2,
        "failures" => [%{"code" => "boot_failed", "stage" => nil, "count" => 2}],
        "skipped" => 1,
        "skipped_by_kind" => %{"plan_skip" => 1}
      }
    ]
  }

  @list %{
    "days" => 7,
    "since" => "2026-12-19T00:00:00Z",
    "workspace_id" => nil,
    "count" => 1,
    "captures" => [
      %{
        "inserted_at" => "2026-12-25T10:00:00.000000Z",
        "task_id" => "bd-abc",
        "repo" => "org/a",
        "state" => "failed",
        "failure_code" => "boot_failed",
        "stage" => nil,
        "skip_kind" => nil,
        "attachments" => 0
      }
    ]
  }

  test "stats --json emits the server body unchanged" do
    stub_get("/api/screenshots/summary", @summary)

    {out, _err, code} = capture(fn -> Screenshots.run(["stats", "--json"]) end)

    assert code == 0
    assert Jason.decode!(out) == @summary
  end

  test "stats renders one block per repo" do
    stub_get("/api/screenshots/summary", @summary)

    {out, _err, code} = capture(fn -> Screenshots.run(["stats"]) end)

    assert code == 0
    assert out =~ "org/a: captured 4 (delivered 3), failed 2, skipped 1"
    assert out =~ "failed  boot_failed: 2"
    assert out =~ "skipped plan_skip: 1"
  end

  test "list --json emits the server body unchanged and renders text rows" do
    stub_get("/api/screenshots/captures", @list)

    {out, _err, code} = capture(fn -> Screenshots.run(["list", "--json"]) end)
    assert code == 0
    assert Jason.decode!(out) == @list

    {out, _err, 0} = capture(fn -> Screenshots.run(["list"]) end)
    assert out =~ "bd-abc"
    assert out =~ "failed boot_failed"
  end

  test "the filters reach the server" do
    test_pid = self()

    Req.Test.stub(Process.get(:bd2_stub_name), fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)
      send(test_pid, {:query, conn.request_path, conn.query_params})
      Req.Test.json(conn, @list)
    end)

    argv = ~w(list --days 30 --repo org/a --task bd-abc --state failed --limit 5)
    {_out, _err, 0} = capture(fn -> Screenshots.run(argv) end)

    assert_receive {:query, "/api/screenshots/captures", query}

    assert query == %{
             "days" => "30",
             "repo" => "org/a",
             "task_id" => "bd-abc",
             "state" => "failed",
             "limit" => "5"
           }
  end
end
