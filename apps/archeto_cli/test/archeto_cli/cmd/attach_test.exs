defmodule ArchetoCli.Cmd.AttachTest do
  @moduledoc "`archeto ticket attach | attachments | attachment-get` (bd-0vq96f)."
  use ArchetoCli.CliCase, async: true

  alias ArchetoCli.Cmd.Attach

  @moduletag :tmp_dir

  # Records each POST body so a test can see what was sent.
  defp record_posts(response_fun) do
    test = self()

    stub_routes([
      {{"post", "/api/issues/bd-1/attachments"},
       fn conn ->
         {:ok, raw, conn} = Plug.Conn.read_body(conn)
         body = Jason.decode!(raw)
         send(test, {:posted, body})
         conn |> Plug.Conn.put_status(201) |> Req.Test.json(response_fun.(body))
       end}
    ])
  end

  # `Req.Test` parses the request with Plug's default parsers, whose JSON limit
  # is 1 MB since Plug 1.21 (the server's endpoint raises it to 8 MB). A request
  # above that is captured at the adapter instead.
  defp record_large_posts(response_fun) do
    test = self()

    Process.put(:bd2_req_options,
      retry: false,
      adapter: fn request ->
        raw = IO.iodata_to_binary(request.body)
        body = Jason.decode!(raw)
        send(test, {:posted, body, byte_size(raw)})
        {request, Req.Response.new(status: 201, body: response_fun.(body))}
      end
    )
  end

  defp ok_batch(body) do
    %{
      "attachments" =>
        for f <- body["files"] do
          %{"id" => "id-" <> f["path"], "path" => f["path"], "kind" => "file", "byte_size" => 1}
        end
    }
  end

  defp make_kit(dir) do
    kit = Path.join(dir, "kit")
    File.mkdir_p!(Path.join(kit, "fonts"))
    File.write!(Path.join(kit, "fonts/Inter.woff2"), "wOF2")
    File.write!(Path.join(kit, "favicon.ico"), <<0, 0, 1, 0>>)
    File.write!(Path.join(kit, "README.md"), "# kit")
    kit
  end

  test "a directory is attached in one call, keeping relative paths", %{tmp_dir: dir} do
    kit = make_kit(dir)
    record_posts(&ok_batch/1)

    {out, _err, code} = capture(fn -> Attach.run(["bd-1", kit]) end)

    assert code == 0
    assert_receive {:posted, %{"files" => files}}
    paths = files |> Enum.map(& &1["path"]) |> Enum.sort()
    assert paths == ["kit/README.md", "kit/favicon.ico", "kit/fonts/Inter.woff2"]
    font = Enum.find(files, &(&1["path"] == "kit/fonts/Inter.woff2"))
    assert Base.decode64!(font["data"]) == "wOF2"
    assert out =~ "3 file"
    assert out =~ "kit/fonts/Inter.woff2"
  end

  test "a single file keeps its name; --path-prefix puts it in a folder", %{tmp_dir: dir} do
    file = Path.join(dir, "logo.svg")
    File.write!(file, "<svg/>")
    record_posts(&ok_batch/1)

    {_out, _err, 0} =
      capture(fn -> Attach.run(["bd-1", file, "--path-prefix", "design/brand"]) end)

    assert_receive {:posted, %{"files" => [%{"path" => "design/brand/logo.svg"}]}}
  end

  test "--caption applies to every file and --json emits the server's answer", %{tmp_dir: dir} do
    file = Path.join(dir, "a.json")
    File.write!(file, "{}")
    record_posts(&ok_batch/1)

    {out, _err, 0} =
      capture(fn -> Attach.run(["bd-1", file, "--caption", "tokens", "--json"]) end)

    assert_receive {:posted, %{"files" => [%{"caption" => "tokens"}]}}
    assert {:ok, %{"attachments" => [%{"path" => "a.json"}]}} = Jason.decode(out)
  end

  test "a big folder is split into several requests under the body limit", %{tmp_dir: dir} do
    kit = Path.join(dir, "big")
    File.mkdir_p!(kit)
    for i <- 1..3, do: File.write!(Path.join(kit, "f#{i}.bin"), :binary.copy("x", 1_500_000))
    record_large_posts(&ok_batch/1)

    {out, _err, 0} = capture(fn -> Attach.run(["bd-1", kit]) end)

    assert_receive {:posted, %{"files" => first}, first_bytes}
    assert_receive {:posted, %{"files" => second}, second_bytes}
    assert max(first_bytes, second_bytes) < 8_000_000
    assert length(first) + length(second) == 3
    assert length(first) < 3
    assert out =~ "3 file"
  end

  test "symlinks are skipped, never followed", %{tmp_dir: dir} do
    kit = make_kit(dir)
    File.ln_s!("/etc/hostname", Path.join(kit, "link"))
    record_posts(&ok_batch/1)

    {_out, err, 0} = capture(fn -> Attach.run(["bd-1", kit]) end)

    assert_receive {:posted, %{"files" => files}}
    refute Enum.any?(files, &String.ends_with?(&1["path"], "link"))
    assert err =~ "skipped symlink"
  end

  test "missing arguments and unreadable paths are refused", %{tmp_dir: dir} do
    {_, err, 1} = capture(fn -> Attach.run([]) end)
    assert err =~ "ticket id"

    {_, err, 1} = capture(fn -> Attach.run(["bd-1"]) end)
    assert err =~ "at least one"

    {_, err, 1} = capture(fn -> Attach.run(["bd-1", Path.join(dir, "nope")]) end)
    assert err =~ "no such file"
  end

  test "a server refusal is shown with its message", %{tmp_dir: dir} do
    file = Path.join(dir, "a.txt")
    File.write!(file, "x")

    stub_post(
      "/api/issues/bd-1/attachments",
      %{
        "error" => %{
          "type" => "conflict",
          "message" => "ticket attachments would exceed 100 bytes"
        }
      },
      409
    )

    {_, err, 1} = capture(fn -> Attach.run(["bd-1", file]) end)
    assert err =~ "would exceed"
  end

  describe "attachments (list)" do
    test "prints kind, path and size" do
      stub_get("/api/issues/bd-1/attachments", %{
        "task_id" => "bd-1",
        "attachments" => [
          %{
            "id" => "a1",
            "kind" => "file",
            "path" => "kit/a.json",
            "byte_size" => 2048,
            "content_type" => "application/json",
            "sha256" => "abcdef0123456789",
            "source" => "operator"
          }
        ]
      })

      {out, _, 0} = capture(fn -> Attach.run_list(["bd-1"]) end)
      assert out =~ "a1"
      assert out =~ "kit/a.json"
      assert out =~ "2.0 KiB"
    end
  end

  describe "attachment-get" do
    test "writes the bytes after checking the sha256", %{tmp_dir: dir} do
      bytes = <<0, 1, 2, 255>>
      sha = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

      stub_get("/api/issues/bd-1/attachments/a1", %{
        "attachment" => %{"id" => "a1", "path" => "kit/x.bin", "filename" => "x.bin"},
        "sha256" => sha,
        "data" => Base.encode64(bytes)
      })

      out = Path.join(dir, "got.bin")
      {_, _, 0} = capture(fn -> Attach.run_get(["bd-1", "a1", "--out", out]) end)
      assert File.read!(out) == bytes
    end

    test "refuses bytes that do not match the sha256, and writes nothing", %{tmp_dir: dir} do
      stub_get("/api/issues/bd-1/attachments/a1", %{
        "attachment" => %{"id" => "a1", "path" => "kit/x.bin"},
        "sha256" => String.duplicate("0", 64),
        "data" => Base.encode64("tampered")
      })

      out = Path.join(dir, "got.bin")
      {_, err, 1} = capture(fn -> Attach.run_get(["bd-1", "a1", "--out", out]) end)
      assert err =~ "sha256"
      refute File.exists?(out)
    end
  end
end
