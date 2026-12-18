defmodule ArchetoWeb.AttachmentControllerTest do
  @moduledoc """
  `GET /attachments/:id` (bd-5hlegn) serves stored bytes to the dashboard origin, so
  only verified raster images go out inline, and every response is locked down.
  """
  use ArchetoWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Archeto.AttachmentFixture, as: Fixture
  alias Archeto.Attachments
  alias Archeto.Repo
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

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "att-ctl-#{System.unique_integer([:positive])}",
        prefix: "act"
      })

    {:ok, issue} = Ash.create(Issue, %{title: "pictures", workspace_id: ws.id})

    {:ok, att} =
      Attachments.create(issue, %{data: Fixture.png(8, 6, salt: "x")}, source: "worker")

    {:ok, conn: dashboard_login(build_conn()), att: att, dir: dir}
  end

  defp blob_path(dir, att), do: Path.wildcard(Path.join([dir, "**", "#{att.sha256}.*"])) |> hd()

  defp assert_locked_down(conn) do
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]

    assert get_resp_header(conn, "content-security-policy") ==
             ["default-src 'none'; img-src 'self'; sandbox"]

    assert [disposition] = get_resp_header(conn, "content-disposition")
    assert disposition =~ ~r/^(inline|attachment)/
  end

  test "a real png is served inline with the lock-down headers", %{conn: conn, att: att} do
    conn = get(conn, ~p"/attachments/#{att.id}")

    assert response(conn, 200)
    assert [type] = get_resp_header(conn, "content-type")
    assert type =~ "image/png"
    assert get_resp_header(conn, "content-disposition") == ["inline"]
    assert_locked_down(conn)
  end

  test "html bytes behind a png record are never served", %{conn: conn, att: att, dir: dir} do
    File.write!(blob_path(dir, att), "<html><script>alert(1)</script></html>")

    conn = get(conn, ~p"/attachments/#{att.id}")

    assert conn.status == 415
    refute response(conn, 415) =~ "<script>"
    assert [type] = get_resp_header(conn, "content-type")
    refute type =~ "html"
    assert_locked_down(conn)
    assert get_resp_header(conn, "content-disposition") != ["inline"]
  end

  test "svg bytes behind a png record are never served", %{conn: conn, att: att, dir: dir} do
    File.write!(blob_path(dir, att), ~s(<svg xmlns="http://www.w3.org/2000/svg"><script/></svg>))

    conn = get(conn, ~p"/attachments/#{att.id}")

    assert conn.status == 415
    assert_locked_down(conn)
  end

  test "a record whose stored type is not an allowlisted raster is refused", ctx do
    %{conn: conn, att: att} = ctx

    for type <- ["text/html", "image/svg+xml"] do
      {1, _} =
        Repo.update_all(
          from(a in Attachments.Attachment, where: a.id == ^att.id),
          set: [content_type: type]
        )

      conn = get(conn, ~p"/attachments/#{att.id}")
      assert conn.status == 415
      assert [ct] = get_resp_header(conn, "content-type")
      refute ct =~ "html"
      refute ct =~ "svg"
      assert_locked_down(conn)
    end
  end

  test "a stored type that disagrees with the sniffed bytes is refused", ctx do
    %{conn: conn, att: att, dir: dir} = ctx
    # The record says jpeg, the blob (moved to where a jpeg lives) is a png.
    png = blob_path(dir, att)
    File.rename!(png, Path.rootname(png) <> ".jpg")

    {1, _} =
      Repo.update_all(
        from(a in Attachments.Attachment, where: a.id == ^att.id),
        set: [content_type: "image/jpeg"]
      )

    conn = get(conn, ~p"/attachments/#{att.id}")
    assert conn.status == 415
  end

  test "errors carry the lock-down headers too", %{conn: conn} do
    conn = get(conn, ~p"/attachments/#{Ecto.UUID.generate()}")
    assert conn.status == 404
    assert_locked_down(conn)
  end

  describe "non-image attachments (bd-0vq96f)" do
    setup %{att: att} do
      {:ok, issue} = Ash.get(Issue, att.task_id)
      {:ok, issue: issue}
    end

    @payloads [
      {"svg", "logo.svg",
       ~s|<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>|},
      {"html", "page.html", "<html><script>alert(1)</script></html>"},
      {"json", "data.json", ~s({"a": 1})},
      {"woff2", "Inter.woff2", "wOF2" <> <<0, 1, 2, 3>>},
      {"ico", "favicon.ico", <<0, 0, 1, 0, 1, 0, 16, 16>>},
      {"zip", "kit.zip", "PK\x03\x04" <> <<0::64>>},
      {"md", "README.md", "# hi\n<script>x</script>"}
    ]

    for {name, filename, body} <- @payloads do
      test "#{name} is a download, never inline or html", %{conn: conn, issue: issue} do
        body = unquote(Macro.escape(body))

        {:ok, att} =
          Attachments.create(issue, %{data: body, filename: unquote(filename)}, source: "worker")

        conn = get(conn, ~p"/attachments/#{att.id}")

        assert response(conn, 200) == body
        assert get_resp_header(conn, "content-type") == ["application/octet-stream"]
        assert [disposition] = get_resp_header(conn, "content-disposition")
        assert disposition =~ ~r/^attachment; filename="#{Regex.escape(unquote(filename))}"/
        refute disposition =~ "inline"
        assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]

        assert get_resp_header(conn, "content-security-policy") ==
                 ["default-src 'none'; img-src 'self'; sandbox"]
      end
    end

    test "a record that claims an image type is still a download when it is a file", ctx do
      %{conn: conn, issue: issue} = ctx
      body = "<html><script>alert(1)</script></html>"
      {:ok, att} = Attachments.create(issue, %{data: body, filename: "x.png"}, source: "worker")

      for type <- ["image/png", "image/svg+xml", "text/html"] do
        {1, _} =
          Repo.update_all(from(a in Attachments.Attachment, where: a.id == ^att.id),
            set: [content_type: type]
          )

        conn = get(conn, ~p"/attachments/#{att.id}")
        assert response(conn, 200) == body
        assert get_resp_header(conn, "content-type") == ["application/octet-stream"]
        assert [<<"attachment", _::binary>>] = get_resp_header(conn, "content-disposition")
      end
    end

    test "the download name cannot inject headers or paths", %{conn: conn, issue: issue} do
      {:ok, att} =
        Attachments.create(issue, %{data: "x", filename: "we\"ird;name\r.txt"}, source: "worker")

      conn = get(conn, ~p"/attachments/#{att.id}")
      assert [disposition] = get_resp_header(conn, "content-disposition")
      refute disposition =~ ~r/[\r\n]/
      assert disposition =~ ~r/^attachment; filename="[A-Za-z0-9._ -]+"$/
    end

    test "a file whose bytes were altered on disk is not served", ctx do
      %{conn: conn, issue: issue, dir: dir} = ctx

      {:ok, att} =
        Attachments.create(issue, %{data: "original", filename: "a.txt"}, source: "worker")

      File.write!(blob_path(dir, att), "tampered")

      conn = get(conn, ~p"/attachments/#{att.id}")
      assert conn.status == 410
      refute conn.resp_body =~ "tampered"
    end
  end
end
