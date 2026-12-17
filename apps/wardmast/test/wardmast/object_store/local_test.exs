defmodule Wardmast.ObjectStore.LocalTest do
  use ExUnit.Case, async: true

  alias Wardmast.ObjectStore

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    {:ok, config} = ObjectStore.Config.from_env(%{"WARDMAST_OBJECT_STORE_PATH" => dir})
    {:ok, config: config, opts: [config: config]}
  end

  test "put then get round-trips and head reports the size", %{opts: opts} do
    assert :ok = ObjectStore.put("a/b/c.txt", "hello", opts)
    assert {:ok, "hello"} = ObjectStore.get("a/b/c.txt", opts)

    assert {:ok, %{key: "a/b/c.txt", size: 5, last_modified: %DateTime{}}} =
             ObjectStore.head("a/b/c.txt", opts)
  end

  test "put overwrites and leaves no partial files", %{opts: opts, tmp_dir: dir} do
    :ok = ObjectStore.put("k", "one", opts)
    :ok = ObjectStore.put("k", "two!", opts)
    assert {:ok, "two!"} = ObjectStore.get("k", opts)
    assert File.ls!(dir) == ["k"]
  end

  test "a missing object is :not_found for get, head and stream", %{opts: opts} do
    assert {:error, :not_found} = ObjectStore.get("nope", opts)
    assert {:error, :not_found} = ObjectStore.head("nope", opts)
    assert {:error, :not_found} = ObjectStore.stream("nope", opts)
  end

  test "delete is idempotent", %{opts: opts} do
    :ok = ObjectStore.put("k", "v", opts)
    assert :ok = ObjectStore.delete("k", opts)
    assert :ok = ObjectStore.delete("k", opts)
    assert {:error, :not_found} = ObjectStore.head("k", opts)
  end

  test "iodata bodies are accepted", %{opts: opts} do
    :ok = ObjectStore.put("k", ["ab", ?c, ["d"]], opts)
    assert {:ok, "abcd"} = ObjectStore.get("k", opts)
  end

  test "streams in and out", %{opts: opts} do
    chunks = Stream.map(1..4, fn i -> String.duplicate("#{i}", 1000) end)
    assert :ok = ObjectStore.put("big", chunks, opts)
    assert {:ok, %{size: 4000}} = ObjectStore.head("big", opts)

    assert {:ok, stream} = ObjectStore.stream("big", Keyword.put(opts, :chunk_size, 1500))
    parts = Enum.to_list(stream)
    assert length(parts) == 3
    assert IO.iodata_to_binary(parts) == IO.iodata_to_binary(Enum.to_list(chunks))
  end

  test "a failing source stream leaves nothing behind", %{opts: opts, tmp_dir: dir} do
    bad =
      Stream.map(1..3, fn
        2 -> raise "boom"
        i -> "x#{i}"
      end)

    assert {:error, {:source, %RuntimeError{}}} = ObjectStore.put("k", bad, opts)
    assert File.ls!(dir) == []
  end

  test "list is a string-prefix match, sorted, recursive", %{opts: opts} do
    for k <- ["logs/2026/a", "logs/2026/b", "logs/2027/a", "logsx", "other"],
        do: :ok = ObjectStore.put(k, k, opts)

    assert {:ok, entries} = ObjectStore.list("logs/2026", opts)
    assert Enum.map(entries, & &1.key) == ["logs/2026/a", "logs/2026/b"]

    assert {:ok, entries} = ObjectStore.list("logs", opts)
    assert Enum.map(entries, & &1.key) == ["logs/2026/a", "logs/2026/b", "logs/2027/a", "logsx"]

    assert {:ok, all} = ObjectStore.list("", opts)
    assert length(all) == 5
    assert {:ok, []} = ObjectStore.list("zzz", opts)
  end

  test "the configured prefix scopes every key and is stripped from listings", %{tmp_dir: dir} do
    {:ok, config} =
      ObjectStore.Config.from_env(%{
        "WARDMAST_OBJECT_STORE_PATH" => dir,
        "WARDMAST_OBJECT_STORE_PREFIX" => "install-1"
      })

    :ok = ObjectStore.put("x", "v", config: config)
    assert File.read!(Path.join([dir, "install-1", "x"])) == "v"
    assert {:ok, [%{key: "x"}]} = ObjectStore.list("", config: config)
  end

  test "unsafe keys are rejected before touching the disk", %{opts: opts, tmp_dir: dir} do
    for key <- ["", "/abs", "../escape", "a/../../b", "a//b", "a/./b", "a\0b", "trailing/"] do
      assert {:error, :invalid_key} = ObjectStore.put(key, "x", opts)
      assert {:error, :invalid_key} = ObjectStore.get(key, opts)
    end

    assert File.ls!(dir) == []
  end

  test "a key through a symlink that leaves the root is refused", %{opts: opts, tmp_dir: dir} do
    outside = Path.join(dir, "outside")
    root = Path.join(dir, "root")
    File.mkdir_p!(outside)
    File.mkdir_p!(root)
    File.ln_s!(outside, Path.join(root, "link"))
    {:ok, config} = ObjectStore.Config.from_env(%{"WARDMAST_OBJECT_STORE_PATH" => root})
    _ = opts

    assert {:error, :invalid_key} = ObjectStore.put("link/x", "v", config: config)
    assert File.ls!(outside) == []
  end

  test "a symlink behind a repeated segment name is refused", %{tmp_dir: dir} do
    outside = Path.join(dir, "outside")
    root = Path.join(dir, "root")
    File.mkdir_p!(outside)
    File.mkdir_p!(Path.join([root, "a", "b"]))
    File.ln_s!(outside, Path.join([root, "a", "b", "a"]))
    {:ok, config} = ObjectStore.Config.from_env(%{"WARDMAST_OBJECT_STORE_PATH" => root})

    assert {:error, :invalid_key} = ObjectStore.put("a/b/a/x", "v", config: config)
    assert File.ls!(outside) == []
  end

  test "list does not follow a symlinked prefix directory", %{tmp_dir: dir} do
    outside = Path.join(dir, "outside")
    root = Path.join(dir, "root")
    File.mkdir_p!(outside)
    File.mkdir_p!(root)
    File.write!(Path.join(outside, "secret"), "s")
    File.ln_s!(outside, Path.join(root, "link"))
    {:ok, config} = ObjectStore.Config.from_env(%{"WARDMAST_OBJECT_STORE_PATH" => root})

    assert {:error, :invalid_key} = ObjectStore.list("link/", config: config)
  end
end
