defmodule ArchetoWeb.TaskDetailAttachmentsTest do
  @moduledoc "The ATTACHMENTS panel of a ticket page (bd-5hlegn): images, with before/after pairs side by side."
  use ArchetoWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import ArchetoWeb.TaskDetailLiveHelpers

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
      Ash.create(Workspace, %{name: "att-ui-#{System.unique_integer([:positive])}", prefix: "aui"})

    {:ok, issue} = Ash.create(Issue, %{title: "has pictures", workspace_id: ws.id})
    {:ok, ws: ws, issue: issue, conn: dashboard_login(build_conn())}
  end

  defp attach(issue, salt, attrs \\ %{}) do
    {:ok, att} =
      Attachments.create(issue, Map.put(attrs, :data, Fixture.png(8, 6, salt: salt)),
        source: "worker"
      )

    att
  end

  test "no panel for a ticket with no attachments", %{conn: conn, issue: issue} do
    {:ok, view, _html} = live_task(conn, ~p"/tasks/#{issue.id}")
    refute has_element?(view, "#panel-attachments")
  end

  test "a before/after pair renders side by side, a lone image on its own", ctx do
    %{conn: conn, issue: issue} = ctx
    before_att = attach(issue, "1", %{role: "before", shot_id: "home", caption: "Old home"})
    after_att = attach(issue, "2", %{role: "after", shot_id: "home", caption: "New home"})
    loose = attach(issue, "3", %{caption: "A mock"})
    lonely = attach(issue, "4", %{role: "after", shot_id: "orphan"})

    {:ok, view, _html} = live_task(conn, ~p"/tasks/#{issue.id}")

    assert has_element?(view, "#panel-attachments")

    # One pair, holding both images in before / after order.
    assert has_element?(
             view,
             "#attachment-pair-home [data-role=before] img[src='/attachments/#{before_att.id}']"
           )

    assert has_element?(
             view,
             "#attachment-pair-home [data-role=after] img[src='/attachments/#{after_att.id}']"
           )

    assert has_element?(view, "#attachment-pair-home[data-layout=side-by-side]")

    # The pair's images are not also rendered as loose tiles.
    refute has_element?(view, "#attachment-#{before_att.id}")
    refute has_element?(view, "#attachment-#{after_att.id}")

    # Loose images, including an `after` with no `before`, are single tiles.
    assert has_element?(view, "#attachment-#{loose.id} img[src='/attachments/#{loose.id}']")
    assert has_element?(view, "#attachment-#{lonely.id} img")
    refute has_element?(view, "#attachment-#{lonely.id}[data-pair]")
  end

  test "a pruned attachment shows a placeholder, not a broken image", %{conn: conn, issue: issue} do
    att = attach(issue, "p", %{caption: "gone soon"})
    prune!(att)

    {:ok, view, _html} = live_task(conn, ~p"/tasks/#{issue.id}")

    assert has_element?(view, "#attachment-#{att.id}[data-pruned] ")
    refute has_element?(view, "#attachment-#{att.id} img")
  end

  test "non-image files list as downloads, never as inline content", %{conn: conn, issue: issue} do
    files = [
      {"logo.svg", ~s|<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>|},
      {"page.html", "<html><script>alert(2)</script></html>"},
      {"Inter.woff2", "wOF2" <> <<0, 1, 2>>}
    ]

    atts =
      for {name, data} <- files do
        {:ok, att} =
          Attachments.create(issue, %{data: data, path: "kit/#{name}"}, source: "coordinator")

        att
      end

    {:ok, view, html} = live_task(conn, ~p"/tasks/#{issue.id}")

    assert has_element?(view, "#panel-attachments")

    for att <- atts do
      assert has_element?(view, "#attachment-#{att.id}[data-kind=file]")

      assert has_element?(
               view,
               "#attachment-#{att.id} a[href='/attachments/#{att.id}'][download]"
             )

      assert has_element?(view, "#attachment-#{att.id}", "kit/")
      # Never an inline renderer for attachment bytes.
      refute has_element?(view, "#attachment-#{att.id} img")
      refute has_element?(view, "#attachment-#{att.id} iframe")
      refute has_element?(view, "#attachment-#{att.id} object")
      refute has_element?(view, "#attachment-#{att.id} embed")
    end

    # The bytes of an SVG or HTML attachment are not in the page.
    refute html =~ "alert(1)"
    refute html =~ "alert(2)"
  end

  test "a pruned file shows a placeholder", %{conn: conn, issue: issue} do
    {:ok, att} = Attachments.create(issue, %{data: "x", path: "a/b.txt"}, source: "worker")
    prune!(att)

    {:ok, view, _html} = live_task(conn, ~p"/tasks/#{issue.id}")
    assert has_element?(view, "#attachment-#{att.id}[data-pruned]")
    refute has_element?(view, "#attachment-#{att.id} a[download]")
  end

  describe "operator upload (bd-0vq96f)" do
    # One file per submit: the LiveViewTest upload channel cannot complete several
    # entries of one input in a single round (the real client does).
    defp upload(view, files) do
      for f <- files do
        view
        |> file_input("#attachment-upload-form", :attachments, [f])
        |> render_upload(f.name)

        view |> form("#attachment-upload-form") |> render_submit()
      end
    end

    test "the form is on the ticket page even before any attachment", %{conn: conn, issue: issue} do
      {:ok, view, _html} = live_task(conn, ~p"/tasks/#{issue.id}")
      assert has_element?(view, "#attachment-upload-form")
    end

    test "uploads any files as source=operator and lists them as downloads", ctx do
      %{conn: conn, issue: issue} = ctx
      {:ok, view, _html} = live_task(conn, ~p"/tasks/#{issue.id}")

      upload(view, [
        %{name: "Inter.woff2", content: "wOF2" <> <<1, 2, 3>>, type: "font/woff2"},
        %{name: "logo.svg", content: "<svg><script>1</script></svg>", type: "image/svg+xml"},
        %{name: "shot.png", content: Fixture.png(8, 6, salt: "up"), type: "image/png"}
      ])

      atts = Attachments.list(issue.id)
      assert Enum.sort(Enum.map(atts, & &1.filename)) == ["Inter.woff2", "logo.svg", "shot.png"]
      assert Enum.all?(atts, &(&1.source == "operator"))
      assert Enum.map(atts, & &1.kind) |> Enum.sort() == ["file", "file", "image"]

      svg = Enum.find(atts, &(&1.filename == "logo.svg"))
      assert has_element?(view, "#attachment-#{svg.id} a[download]")
      refute has_element?(view, "#attachment-#{svg.id} img")
    end

    test "an over-limit file is refused and nothing is stored", ctx do
      %{conn: conn, issue: issue} = ctx
      current = Application.get_env(:archeto, :attachments, [])

      Application.put_env(
        :archeto,
        :attachments,
        Keyword.merge(current, max_file_bytes: 10, max_image_bytes: 10)
      )

      {:ok, view, _html} = live_task(conn, ~p"/tasks/#{issue.id}")

      input =
        file_input(view, "#attachment-upload-form", :attachments, [
          %{name: "big.bin", content: String.duplicate("x", 11), type: "application/octet-stream"}
        ])

      assert {:error, [[_, :too_large]]} = render_upload(input, "big.bin")
      assert Attachments.list(issue.id) == []
    end
  end

  describe "GET /attachments/:id" do
    test "serves the bytes with nosniff and a sandboxing CSP", %{conn: conn, issue: issue} do
      data = Fixture.png(8, 6, salt: "serve")
      {:ok, att} = Attachments.create(issue, %{data: data}, source: "worker")

      conn = get(conn, ~p"/attachments/#{att.id}")

      assert response(conn, 200) == data
      assert get_resp_header(conn, "content-type") |> hd() =~ "image/png"
      assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]

      assert get_resp_header(conn, "content-security-policy") == [
               "default-src 'none'; img-src 'self'; sandbox"
             ]
    end

    test "needs a dashboard login", %{issue: issue} do
      att = attach(issue, "auth")
      conn = get(build_conn(), ~p"/attachments/#{att.id}")
      assert conn.status in [302, 401, 403]
    end

    test "a pruned attachment is 410, an unknown id 404", %{conn: conn, issue: issue} do
      att = attach(issue, "gone")

      prune!(att)

      assert conn |> get(~p"/attachments/#{att.id}") |> response(410)
      assert conn |> get(~p"/attachments/#{Ecto.UUID.generate()}") |> response(404)
      assert conn |> get("/attachments/not-a-uuid") |> response(404)
    end
  end

  # What the retention sweep does to a row: the blob goes, `pruned_at` is set.
  defp prune!(att) do
    Ecto.Adapters.SQL.query!(
      Repo,
      "UPDATE ticket_attachments SET pruned_at = ? WHERE id = ?",
      [DateTime.to_iso8601(DateTime.utc_now()), att.id]
    )
  end
end
