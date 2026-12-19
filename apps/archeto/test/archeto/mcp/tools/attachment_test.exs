defmodule Archeto.MCP.Tools.AttachmentTest do
  use Archeto.DataCase, async: false

  alias Archeto.AttachmentFixture, as: Fixture
  alias Archeto.Attachments
  alias Archeto.MCP.Catalog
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

    {:ok, ws} = Ash.create(Workspace, %{name: "mcp-att-a", prefix: "maa"})
    {:ok, other_ws} = Ash.create(Workspace, %{name: "mcp-att-b", prefix: "mab"})
    mine = make_issue(ws, "mine")
    sibling = make_issue(ws, "sibling")
    foreign = make_issue(other_ws, "foreign")

    worker = %Scope{tier: :worker, workspace_id: ws.id, task_id: mine.id}
    coordinator = %Scope{tier: :coordinator, workspace_id: nil}
    bound = %Scope{tier: :coordinator, workspace_id: ws.id}
    refine = %Scope{tier: :refine, workspace_id: ws.id, issue_id: mine.id, session_id: "s"}

    {:ok,
     ws: ws,
     mine: mine,
     sibling: sibling,
     foreign: foreign,
     worker: worker,
     coordinator: coordinator,
     bound: bound,
     refine: refine}
  end

  defp make_issue(ws, title) do
    {:ok, issue} = Ash.create(Issue, %{title: title, workspace_id: ws.id, acceptance: "- ac"})
    issue
  end

  defp b64(data), do: Base.encode64(data)

  describe "ticket_attach" do
    test "a worker attaches to its own ticket; the source comes from its tier", ctx do
      assert {:ok, %{attachment: att}} =
               Catalog.call(ctx.worker, "ticket_attach", %{
                 "data" => b64(Fixture.png(100, 50)),
                 "filename" => "after.png",
                 "caption" => "The new button",
                 "role" => "after",
                 "shot_id" => "home"
               })

      assert att.task_id == ctx.mine.id
      assert att.source == "worker"
      assert att.content_type == "image/png"
      assert {att.width, att.height} == {100, 50}
      assert att.role == "after"
      assert att.url == "/attachments/#{att.id}"
      assert [%{id: id}] = Attachments.list(ctx.mine.id)
      assert id == att.id
    end

    test "a worker cannot attach to another ticket, even in its own workspace", ctx do
      assert {:rpc_error, _, _} =
               Catalog.call(ctx.worker, "ticket_attach", %{
                 "id" => ctx.sibling.id,
                 "data" => b64(Fixture.png())
               })

      assert Attachments.list(ctx.sibling.id) == []
    end

    test "a coordinator attaches to any ticket; a bound one reaches only its workspace", ctx do
      assert {:ok, %{attachment: %{source: "coordinator"}}} =
               Catalog.call(ctx.coordinator, "ticket_attach", %{
                 "id" => ctx.sibling.id,
                 "data" => b64(Fixture.jpeg())
               })

      assert {:tool_error, _, "not_found"} =
               Catalog.call(ctx.bound, "ticket_attach", %{
                 "id" => ctx.foreign.id,
                 "data" => b64(Fixture.png())
               })

      assert Attachments.list(ctx.foreign.id) == []
    end

    test "the source is never taken from the arguments", ctx do
      {:ok, tool} = Catalog.fetch("ticket_attach")
      schema = tool.input_schema
      refute Map.has_key?(schema["properties"], "source")

      assert {:tool_error, _, "validation_error"} =
               Catalog.call(ctx.worker, "ticket_attach", %{
                 "data" => b64(Fixture.png()),
                 "source" => "arbiter-capture"
               })
    end

    test "rejects bad base64 and oversize images", ctx do
      assert {:tool_error, "data is not valid base64", "validation_error"} =
               Catalog.call(ctx.worker, "ticket_attach", %{"data" => "!!!not base64"})

      assert {:tool_error, "image exceeds" <> _, "validation_error"} =
               Catalog.call(ctx.worker, "ticket_attach", %{
                 "data" => b64(Fixture.png(4, 3, bytes: 2_097_153))
               })

      assert Attachments.list(ctx.mine.id) == []
    end

    test "a refine session cannot attach", ctx do
      assert {:rpc_error, _, _} =
               Catalog.call(ctx.refine, "ticket_attach", %{"data" => b64(Fixture.png())})
    end
  end

  describe "ticket_attachment_list" do
    setup ctx do
      {:ok, _} =
        Attachments.create(
          ctx.mine,
          %{data: Fixture.png(4, 3, salt: "1"), role: "before", shot_id: "p"},
          source: "worker"
        )

      {:ok, _} =
        Attachments.create(
          ctx.mine,
          %{data: Fixture.png(4, 3, salt: "2"), role: "after", shot_id: "p"},
          source: "worker"
        )

      {:ok, _} = Attachments.create(ctx.sibling, %{data: Fixture.png()}, source: "worker")
      :ok
    end

    test "a worker lists its own ticket's attachments, metadata only", ctx do
      assert {:ok, %{task_id: id, attachments: [first, second]}} =
               Catalog.call(ctx.worker, "ticket_attachment_list", %{})

      assert id == ctx.mine.id
      assert {first.role, second.role} == {"before", "after"}
      refute Map.has_key?(first, :data)
      assert first.url =~ "/attachments/"
    end

    test "a worker cannot list a sibling's attachments", ctx do
      assert {:rpc_error, _, _} =
               Catalog.call(ctx.worker, "ticket_attachment_list", %{"id" => ctx.sibling.id})
    end

    test "a coordinator lists any ticket's; a workspace-bound one gets not-found cross-workspace",
         ctx do
      assert {:ok, %{attachments: [_]}} =
               Catalog.call(ctx.coordinator, "ticket_attachment_list", %{"id" => ctx.sibling.id})

      assert {:tool_error, _, "not_found"} =
               Catalog.call(ctx.bound, "ticket_attachment_list", %{"id" => ctx.foreign.id})

      assert {:tool_error, _, "validation_error"} =
               Catalog.call(ctx.coordinator, "ticket_attachment_list", %{})
    end

    test "a refine session may read", ctx do
      assert {:ok, %{attachments: [_, _]}} =
               Catalog.call(ctx.refine, "ticket_attachment_list", %{})
    end
  end

  describe "ticket_attach with any file (bd-0vq96f)" do
    test "a worker attaches a non-image with a relative path", ctx do
      assert {:ok, %{attachment: att}} =
               Catalog.call(ctx.worker, "ticket_attach", %{
                 "data" => b64("wOF2" <> <<0, 1, 2, 3>>),
                 "path" => "kit/fonts/Inter.woff2"
               })

      assert att.kind == "file"
      assert att.path == "kit/fonts/Inter.woff2"
      assert att.filename == "Inter.woff2"
      assert att.content_type == "font/woff2"
      assert att.task_id == ctx.mine.id
    end

    test "non-images are no longer refused (svg, html)", ctx do
      assert {:ok, %{attachment: %{kind: "file", content_type: "application/octet-stream"}}} =
               Catalog.call(ctx.worker, "ticket_attach", %{
                 "data" => b64("<svg/>"),
                 "filename" => "x.png"
               })
    end

    test "`files` attaches a whole folder in one call, keeping the paths", ctx do
      files = [
        %{"data" => b64("{}"), "path" => "kit/a.json"},
        %{"data" => b64("# hi"), "path" => "kit/docs/b.md", "caption" => "readme"},
        %{"data" => b64(Fixture.png(8, 8)), "path" => "kit/img/c.png"}
      ]

      assert {:ok, %{attachments: atts}} =
               Catalog.call(ctx.coordinator, "ticket_attach", %{
                 "id" => ctx.mine.id,
                 "files" => files
               })

      assert Enum.map(atts, & &1.path) == ["kit/a.json", "kit/docs/b.md", "kit/img/c.png"]
      assert Enum.map(atts, & &1.kind) == ["file", "file", "image"]
      assert length(Attachments.list(ctx.mine.id)) == 3
    end

    test "`files` is all-or-nothing and names the bad entry", ctx do
      files = [
        %{"data" => b64("ok"), "path" => "a.txt"},
        %{"data" => b64("bad"), "path" => "../escape"}
      ]

      assert {:tool_error, message, "validation_error"} =
               Catalog.call(ctx.worker, "ticket_attach", %{"files" => files})

      assert message =~ "files[1]"
      assert Attachments.list(ctx.mine.id) == []
    end

    test "`data` and `files` are mutually exclusive, and one is required", ctx do
      assert {:tool_error, _, "validation_error"} =
               Catalog.call(ctx.worker, "ticket_attach", %{
                 "data" => b64("x"),
                 "files" => [%{"data" => b64("y"), "path" => "y"}]
               })

      assert {:tool_error, _, "validation_error"} = Catalog.call(ctx.worker, "ticket_attach", %{})
    end

    test "a worker cannot bulk-attach to a sibling's ticket", ctx do
      assert {:rpc_error, _, _} =
               Catalog.call(ctx.worker, "ticket_attach", %{
                 "id" => ctx.sibling.id,
                 "files" => [%{"data" => b64("x"), "path" => "x"}]
               })
    end

    test "the tool description names the new types and the worker read path", _ctx do
      {:ok, tool} = Catalog.fetch("ticket_attach")
      assert tool.description =~ "any file"
      assert tool.description =~ "ticket_attachment_get"
    end
  end

  describe "ticket_attachment_get" do
    setup ctx do
      bytes = <<0, 1, 2, 255, 254, "font bytes">>

      {:ok, blob} =
        Attachments.create(ctx.mine, %{data: bytes, path: "kit/f.woff2"}, source: "coordinator")

      {:ok, image} = Attachments.create(ctx.mine, %{data: Fixture.png(5, 5)}, source: "worker")
      {:ok, theirs} = Attachments.create(ctx.sibling, %{data: "sibling"}, source: "worker")
      {:ok, bytes: bytes, blob: blob, image: image, theirs: theirs}
    end

    test "a worker reads its own attachment: base64 bytes plus a checkable sha256", ctx do
      assert {:ok, %{attachment: meta, data: data, encoding: "base64", sha256: sha}} =
               Catalog.call(ctx.worker, "ticket_attachment_get", %{"attachment_id" => ctx.blob.id})

      assert meta.path == "kit/f.woff2"
      assert Base.decode64!(data) == ctx.bytes
      assert sha == Base.encode16(:crypto.hash(:sha256, ctx.bytes), case: :lower)
      assert sha == meta.sha256
    end

    test "images are readable too", ctx do
      assert {:ok, %{data: data}} =
               Catalog.call(ctx.worker, "ticket_attachment_get", %{
                 "attachment_id" => ctx.image.id
               })

      assert Base.decode64!(data) == Fixture.png(5, 5)
    end

    test "a worker cannot read a sibling ticket's attachment", ctx do
      assert {:tool_error, _, "not_found"} =
               Catalog.call(ctx.worker, "ticket_attachment_get", %{
                 "attachment_id" => ctx.theirs.id
               })

      assert {:rpc_error, _, _} =
               Catalog.call(ctx.worker, "ticket_attachment_get", %{
                 "id" => ctx.sibling.id,
                 "attachment_id" => ctx.theirs.id
               })
    end

    test "a coordinator names the ticket; a bound one cannot cross workspaces", ctx do
      assert {:ok, %{data: _}} =
               Catalog.call(ctx.coordinator, "ticket_attachment_get", %{
                 "id" => ctx.sibling.id,
                 "attachment_id" => ctx.theirs.id
               })

      assert {:tool_error, _, "not_found"} =
               Catalog.call(ctx.bound, "ticket_attachment_get", %{
                 "id" => ctx.foreign.id,
                 "attachment_id" => ctx.theirs.id
               })
    end

    test "an unknown attachment, a pruned one and a tampered blob are errors", ctx do
      assert {:tool_error, _, "not_found"} =
               Catalog.call(ctx.worker, "ticket_attachment_get", %{
                 "attachment_id" => Ecto.UUID.generate()
               })

      assert {:tool_error, _, "validation_error"} =
               Catalog.call(ctx.worker, "ticket_attachment_get", %{})

      File.write!(blob_path(ctx.blob), "tampered")

      assert {:tool_error, message, _} =
               Catalog.call(ctx.worker, "ticket_attachment_get", %{"attachment_id" => ctx.blob.id})

      assert message =~ "sha256"
    end
  end

  defp blob_path(att) do
    Path.join([
      Attachments.root(),
      att.workspace_id,
      String.slice(att.sha256, 0, 2),
      "#{att.sha256}.bin"
    ])
  end
end
