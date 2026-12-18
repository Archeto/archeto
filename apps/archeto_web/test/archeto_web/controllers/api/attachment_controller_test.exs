defmodule ArchetoWeb.Api.AttachmentControllerTest do
  @moduledoc "`POST|GET /api/issues/:task_id/attachments` — the REST twin of `ticket_attach` / `ticket_attachment_list`."
  use ArchetoWeb.ConnCase, async: false

  alias Archeto.AttachmentFixture, as: Fixture
  alias Archeto.Attachments
  alias Archeto.MCP.Scope
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.Workspace

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:archeto, :attachments)
    Application.put_env(:archeto, :attachments, root: dir)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:archeto, :attachments, previous),
        else: Application.delete_env(:archeto, :attachments)
    end)

    ws = Ash.create!(Workspace, %{name: "att-api-a", prefix: "aaa"})
    other_ws = Ash.create!(Workspace, %{name: "att-api-b", prefix: "aab"})
    mine = make_issue(ws, "mine")
    sibling = make_issue(ws, "sibling")
    foreign = make_issue(other_ws, "foreign")

    {:ok, ws: ws, mine: mine, sibling: sibling, foreign: foreign}
  end

  defp make_issue(ws, title),
    do: Ash.create!(Issue, %{title: title, workspace_id: ws.id, acceptance: "- ac"})

  defp as(token) do
    Phoenix.ConnTest.build_conn()
    |> Map.put(:remote_ip, {127, 0, 0, 1})
    |> put_req_header("accept", "application/json")
    |> put_req_header("authorization", "Bearer #{token}")
  end

  defp body(data, extra \\ %{}), do: Map.put(extra, "data", Base.encode64(data))

  test "a coordinator attaches and lists", %{conn: conn, mine: mine} do
    conn =
      post(
        conn,
        ~p"/api/issues/#{mine.id}/attachments",
        body(Fixture.png(64, 32), %{"caption" => "hi", "role" => "before", "shot_id" => "home"})
      )

    assert %{
             "attachment" => %{"id" => id, "source" => "coordinator", "width" => 64, "url" => url}
           } =
             json_response(conn, 201)

    assert url == "/attachments/#{id}"

    listed =
      conn
      |> recycle_with_token()
      |> get(~p"/api/issues/#{mine.id}/attachments")
      |> json_response(200)

    assert %{
             "task_id" => _,
             "attachments" => [%{"id" => ^id, "caption" => "hi", "role" => "before"}]
           } = listed
  end

  defp recycle_with_token(_conn), do: coordinator_conn()

  test "a worker attaches to and lists its own ticket", %{mine: mine} do
    token = Scope.mint_worker(mine)

    created =
      token
      |> as()
      |> post(~p"/api/issues/#{mine.id}/attachments", body(Fixture.jpeg()))
      |> json_response(201)

    assert %{"attachment" => %{"source" => "worker", "content_type" => "image/jpeg"}} = created

    assert %{"attachments" => [_]} =
             token |> as() |> get(~p"/api/issues/#{mine.id}/attachments") |> json_response(200)
  end

  test "a worker is refused another ticket's attachments, even in its own workspace", %{
    mine: mine,
    sibling: sibling
  } do
    token = Scope.mint_worker(mine)

    assert token
           |> as()
           |> post(~p"/api/issues/#{sibling.id}/attachments", body(Fixture.png()))
           |> json_response(403)

    assert token |> as() |> get(~p"/api/issues/#{sibling.id}/attachments") |> json_response(403)
    assert Attachments.list(sibling.id) == []
  end

  test "a workspace-bound coordinator cannot reach another workspace's ticket", %{
    ws: ws,
    foreign: foreign
  } do
    token = Scope.mint_coordinator(ws.id)

    assert token
           |> as()
           |> post(~p"/api/issues/#{foreign.id}/attachments", body(Fixture.png()))
           |> json_response(404)

    assert token |> as() |> get(~p"/api/issues/#{foreign.id}/attachments") |> json_response(404)
    assert Attachments.list(foreign.id) == []
  end

  test "an unknown ticket is a 404", %{conn: conn} do
    assert conn |> get(~p"/api/issues/nope-123/attachments") |> json_response(404)
  end

  test "a request cannot set the source", %{conn: conn, mine: mine} do
    conn =
      post(
        conn,
        ~p"/api/issues/#{mine.id}/attachments",
        body(Fixture.png(), %{"source" => "arbiter-capture"})
      )

    assert %{"error" => %{"type" => "validation_error"}} = json_response(conn, 422)
    assert Attachments.list(mine.id) == []
  end

  test "rejects an oversize image and a missing body, and takes a non-image as a file", %{
    conn: conn,
    mine: mine
  } do
    big =
      post(
        conn,
        ~p"/api/issues/#{mine.id}/attachments",
        body(Fixture.png(4, 3, bytes: 2_097_153))
      )

    assert %{"error" => %{"type" => "validation_error", "details" => %{"reason" => "too_large"}}} =
             json_response(big, 422)

    svg = post(coordinator_conn(), ~p"/api/issues/#{mine.id}/attachments", body("<svg/>"))

    # A non-image is a plain file now (bd-0vq96f), not an error.
    assert %{"attachment" => %{"kind" => "file", "content_type" => "application/octet-stream"}} =
             json_response(svg, 201)

    none = post(coordinator_conn(), ~p"/api/issues/#{mine.id}/attachments", %{})
    assert json_response(none, 422)
    assert length(Attachments.list(mine.id)) == 1
  end

  test "attaches non-image files with a relative path and lists them", %{conn: conn, mine: mine} do
    for {name, data} <- [
          {"a/fonts/Inter.woff2", "wOF2" <> <<1, 2, 3>>},
          {"a/favicon.ico", <<0, 0, 1, 0, 1, 0>>},
          {"a/data.json", ~s({"k": 1})},
          {"a/README.md", "# kit"},
          {"a/logo.svg", "<svg><script>1</script></svg>"},
          {"a/kit.zip", "PK\x03\x04" <> <<0::64>>}
        ] do
      conn = post(conn, ~p"/api/issues/#{mine.id}/attachments", body(data, %{"path" => name}))

      assert %{"attachment" => %{"kind" => "file", "path" => ^name, "byte_size" => size}} =
               json_response(conn, 201)

      assert size == byte_size(data)
    end

    listed =
      coordinator_conn() |> get(~p"/api/issues/#{mine.id}/attachments") |> json_response(200)

    assert length(listed["attachments"]) == 6
  end

  test "a `files` batch attaches a folder all or nothing", %{conn: conn, mine: mine} do
    files = [
      %{"data" => Base.encode64("{}"), "path" => "kit/a.json"},
      %{"data" => Base.encode64("hi"), "path" => "kit/b/c.txt"}
    ]

    ok = post(conn, ~p"/api/issues/#{mine.id}/attachments", %{"files" => files})

    assert %{"attachments" => [%{"path" => "kit/a.json"}, %{"path" => "kit/b/c.txt"}]} =
             json_response(ok, 201)

    bad =
      post(coordinator_conn(), ~p"/api/issues/#{mine.id}/attachments", %{
        "files" => files ++ [%{"data" => Base.encode64("x"), "path" => "../x"}]
      })

    assert %{"error" => %{"type" => "validation_error", "message" => message}} =
             json_response(bad, 422)

    assert message =~ "files[2]"
    assert length(Attachments.list(mine.id)) == 2
  end

  test "GET /attachments/:id returns the bytes (base64) with a verifiable sha256", %{
    conn: conn,
    mine: mine,
    sibling: sibling
  } do
    bytes = <<0, 255, 1, 2, "kit">>
    {:ok, att} = Attachments.create(mine, %{data: bytes, path: "k/x.bin"}, source: "coordinator")
    {:ok, theirs} = Attachments.create(sibling, %{data: "other"}, source: "coordinator")

    got = conn |> get(~p"/api/issues/#{mine.id}/attachments/#{att.id}") |> json_response(200)
    assert Base.decode64!(got["data"]) == bytes
    assert got["sha256"] == Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    assert got["attachment"]["path"] == "k/x.bin"

    # A worker reads its own ticket's, never a sibling's.
    token = Scope.mint_worker(mine)

    assert token
           |> as()
           |> get(~p"/api/issues/#{mine.id}/attachments/#{att.id}")
           |> json_response(200)

    assert token
           |> as()
           |> get(~p"/api/issues/#{sibling.id}/attachments/#{theirs.id}")
           |> json_response(403)

    # An attachment of another ticket under this ticket's URL is a 404.
    assert coordinator_conn()
           |> get(~p"/api/issues/#{mine.id}/attachments/#{theirs.id}")
           |> json_response(404)
  end
end
