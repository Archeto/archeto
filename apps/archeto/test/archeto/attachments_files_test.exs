defmodule Archeto.AttachmentsFilesTest do
  @moduledoc "Non-image ticket attachments (bd-0vq96f): any file type, relative paths, bulk, limits."
  use Archeto.DataCase, async: false

  alias Archeto.AttachmentFixture, as: Fixture
  alias Archeto.Attachments
  alias Archeto.Attachments.Attachment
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

    {:ok, ws} = Ash.create(Workspace, %{name: "att-files-ws", prefix: "atf"})

    {:ok, issue} =
      Ash.create(Issue, %{title: "has files", workspace_id: ws.id, acceptance: "- ac"})

    {:ok, issue: issue, root: dir}
  end

  defp put_limits(overrides) do
    current = Application.get_env(:archeto, :attachments, [])
    Application.put_env(:archeto, :attachments, Keyword.merge(current, overrides))
  end

  defp attach(issue, data, attrs \\ %{}) do
    Attachments.create(issue, Map.put(attrs, :data, data), source: "worker")
  end

  # Sample payloads for the kinds of file the design kit held.
  @woff2 "wOF2" <> <<0, 1, 0, 0, 0, 0, 0, 8, 1, 2, 3, 4>>
  @svg ~s|<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>|
  @ico <<0, 0, 1, 0, 1, 0, 16, 16, 0, 0, 1, 0, 32, 0, 0, 0, 0, 0, 22, 0, 0, 0>>
  @json ~s({"name": "kit", "files": 41})
  @md "# Design kit\n\nSee `fonts/`.\n"
  # A zip local-file-header + end-of-central-directory, enough to be "an archive".
  @zip "PK\x03\x04" <> :binary.copy(<<0>>, 26) <> "PK\x05\x06" <> :binary.copy(<<0>>, 18)

  describe "create/3 with a non-image file" do
    for {name, ext, type, body} <- [
          {"woff2", "woff2", "font/woff2", quote(do: @woff2)},
          {"svg", "svg", "image/svg+xml", quote(do: @svg)},
          {"ico", "ico", "image/vnd.microsoft.icon", quote(do: @ico)},
          {"json", "json", "application/json", quote(do: @json)},
          {"md", "md", "text/markdown", quote(do: @md)},
          {"zip", "zip", "application/zip", quote(do: @zip)}
        ] do
      test "stores a #{name} file as kind=file with an extension-derived type", %{
        issue: issue,
        root: root
      } do
        data = unquote(body)

        assert {:ok, %Attachment{} = att} =
                 attach(issue, data, %{
                   filename: "kit.#{unquote(ext)}",
                   path: "kit/sub/kit.#{unquote(ext)}"
                 })

        assert att.kind == "file"
        assert att.content_type == unquote(type)
        assert att.path == "kit/sub/kit.#{unquote(ext)}"
        assert att.filename == "kit.#{unquote(ext)}"
        assert {att.width, att.height} == {nil, nil}
        assert att.byte_size == byte_size(data)
        assert att.sha256 == Base.encode16(:crypto.hash(:sha256, data), case: :lower)

        blob =
          Path.join([root, att.workspace_id, String.slice(att.sha256, 0, 2), "#{att.sha256}.bin"])

        assert File.read!(blob) == data
        assert {:ok, ^data} = Attachments.read_blob(att)
      end
    end

    test "an unknown extension is application/octet-stream", %{issue: issue} do
      assert {:ok, %{content_type: "application/octet-stream", kind: "file"}} =
               attach(issue, "whatever", %{filename: "blob.xyz"})

      assert {:ok, %{content_type: "application/octet-stream"}} = attach(issue, "no name here")
    end

    test "the filename never makes a file an image: a .png of HTML stays a plain file", %{
      issue: issue
    } do
      assert {:ok, att} = attach(issue, "<html><script>x</script></html>", %{filename: "x.png"})
      assert att.kind == "file"
      assert att.content_type == "application/octet-stream"
    end

    test "images are unchanged: kind image, sniffed type, dimensions", %{issue: issue} do
      assert {:ok, att} = attach(issue, Fixture.png(10, 20), %{filename: "a.png"})
      assert {att.kind, att.content_type, att.width, att.height} == {"image", "image/png", 10, 20}
    end

    test "a truncated image header is still refused as corrupt", %{issue: issue} do
      assert {:error, {:invalid, _, %{reason: "corrupt"}}} =
               attach(issue, <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0>>)
    end

    test "before/after pairing is only for images", %{issue: issue} do
      assert {:error, {:invalid, message}} =
               attach(issue, @json, %{filename: "a.json", role: "before", shot_id: "x"})

      assert message =~ "images"
    end

    test "serialize carries kind, path and a download url", %{issue: issue} do
      {:ok, att} = attach(issue, @json, %{path: "a/b.json"})
      s = Attachments.serialize(att)
      assert %{kind: "file", path: "a/b.json", url: "/attachments/" <> _} = s
    end
  end

  describe "relative paths" do
    test "are normalised and validated", %{issue: issue} do
      assert {:ok, %{path: "a/b/c.txt"}} = attach(issue, "x", %{path: "a//b/./c.txt"})
      assert {:ok, %{path: "a/b.txt", filename: "b.txt"}} = attach(issue, "y", %{path: "a/b.txt"})

      for bad <- ["/etc/passwd", "../x", "a/../../x", "a/../b", "a\\b", "C:\\x", "", "a/\0b"] do
        assert {:error, {:invalid, _}} = attach(issue, "z", %{path: bad}),
               "expected #{inspect(bad)} to be refused"
      end

      too_long = String.duplicate("a/", 300) <> "f"
      assert {:error, {:invalid, _}} = attach(issue, "z", %{path: too_long})
    end
  end

  describe "limits" do
    test "the non-image per-file default is 5 MiB and separate from the image limit", %{
      issue: issue
    } do
      limits = Attachments.limits()
      assert limits.max_file_bytes == 5 * 1024 * 1024
      assert limits.max_image_bytes == 2 * 1024 * 1024

      assert {:ok, _} =
               attach(issue, :binary.copy("a", 2 * 1024 * 1024 + 1), %{filename: "big.bin"})

      assert {:error, {:invalid, msg, %{reason: "too_large", limit: lim}}} =
               attach(issue, :binary.copy("b", 5 * 1024 * 1024 + 1), %{filename: "huge.bin"})

      assert lim == 5 * 1024 * 1024
      assert msg =~ "file"
    end

    test "max_file_bytes is configurable and enforced exactly", %{issue: issue} do
      put_limits(max_file_bytes: 10)

      assert {:error, {:invalid, _, %{reason: "too_large", limit: 10}}} =
               attach(issue, "12345678901")

      assert {:ok, _} = attach(issue, "1234567890")
    end

    test "the per-ticket byte and file ceilings count files too", %{issue: issue} do
      put_limits(max_ticket_bytes: 25, max_ticket_files: 3)
      assert {:ok, _} = attach(issue, String.duplicate("a", 10))
      assert {:ok, _} = attach(issue, String.duplicate("b", 10))

      assert {:error, {:conflict, _, %{reason: "ticket_byte_limit"}}} =
               attach(issue, String.duplicate("c", 10))

      assert {:ok, _} = attach(issue, "ddd")

      assert {:error, {:conflict, _, %{reason: "ticket_file_limit"}}} = attach(issue, "e")
    end

    test "decode_base64 admits a file-sized payload but not a larger one" do
      put_limits(max_file_bytes: 300, max_image_bytes: 100)
      assert {:ok, _} = Attachments.decode_base64(Base.encode64(:binary.copy("x", 300)))

      assert {:error, {:invalid, _, %{reason: "too_large"}}} =
               Attachments.decode_base64(Base.encode64(:binary.copy("x", 5000)))
    end
  end

  describe "create_many/3 (bulk)" do
    test "stores every file with its relative path, all or nothing", %{issue: issue} do
      files = [
        %{data: @woff2, path: "kit/fonts/a.woff2"},
        %{data: @svg, path: "kit/logo.svg", caption: "logo"},
        %{data: Fixture.png(8, 8), path: "kit/img/x.png"}
      ]

      assert {:ok, atts} = Attachments.create_many(issue, files, source: "coordinator")
      assert Enum.map(atts, & &1.path) == ["kit/fonts/a.woff2", "kit/logo.svg", "kit/img/x.png"]
      assert Enum.map(atts, & &1.kind) == ["file", "file", "image"]
      assert length(Attachments.list(issue.id)) == 3
    end

    test "one bad file stores nothing and says which", %{issue: issue} do
      files = [%{data: "ok", path: "a.txt"}, %{data: "bad", path: "../escape"}]

      assert {:error, {:invalid, message}} =
               Attachments.create_many(issue, files, source: "worker")

      assert message =~ "files[1]"
      assert Attachments.list(issue.id) == []
    end

    test "the ticket ceilings apply to the batch as a whole", %{issue: issue} do
      put_limits(max_ticket_files: 2)
      files = for i <- 1..3, do: %{data: "f#{i}", path: "f#{i}.txt"}

      assert {:error, {:conflict, _, %{reason: "ticket_file_limit"}}} =
               Attachments.create_many(issue, files, source: "worker")

      assert Attachments.list(issue.id) == []

      put_limits(max_ticket_files: 200, max_ticket_bytes: 5)

      assert {:error, {:conflict, _, %{reason: "ticket_byte_limit"}}} =
               Attachments.create_many(
                 issue,
                 [%{data: "abc", path: "a"}, %{data: "def", path: "b"}],
                 source: "worker"
               )

      assert Attachments.list(issue.id) == []
    end

    test "an empty batch is refused", %{issue: issue} do
      assert {:error, {:invalid, _}} = Attachments.create_many(issue, [], source: "worker")
    end
  end

  describe "fetch/1 (bytes + sha256)" do
    test "returns the bytes and verifies the recorded sha256", %{issue: issue} do
      {:ok, att} = attach(issue, @json, %{path: "k.json"})
      assert {:ok, @json, sha} = Attachments.fetch(att)
      assert sha == att.sha256
    end

    test "refuses bytes that no longer match the recorded hash", %{issue: issue, root: root} do
      {:ok, att} = attach(issue, @json, %{path: "k.json"})

      blob =
        Path.join([root, att.workspace_id, String.slice(att.sha256, 0, 2), "#{att.sha256}.bin"])

      File.write!(blob, "tampered")
      assert {:error, :integrity} = Attachments.fetch(att)
    end

    test "a pruned or missing blob is an error", %{issue: issue, root: root} do
      {:ok, att} = attach(issue, @json, %{path: "k.json"})
      assert {:error, :pruned} = Attachments.fetch(%{att | pruned_at: DateTime.utc_now()})
      File.rm_rf!(root)
      assert {:error, :missing} = Attachments.fetch(att)
    end
  end

  describe "retention" do
    test "a pruned file blob is removed with the right extension", %{issue: issue, root: root} do
      {:ok, att} = attach(issue, @json, %{path: "k.json"})
      Attachments.purge_task(issue.id)

      blob =
        Path.join([root, att.workspace_id, String.slice(att.sha256, 0, 2), "#{att.sha256}.bin"])

      refute File.exists?(blob)
    end
  end
end
