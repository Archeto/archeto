defmodule Archeto.PodMode.MemoryMirrorTest.UnreachableStore do
  @moduledoc false
  def list(_prefix, _opts), do: {:error, {:transport, :econnrefused}}
  def get(_key, _opts), do: {:error, {:transport, :econnrefused}}
  def put(_key, _body, _opts), do: raise("a push must never run before a successful pull")
  def delete(_key, _opts), do: raise("a push must never run before a successful pull")
end

defmodule Archeto.PodMode.MemoryMirrorTest.PartialStore do
  @moduledoc false
  # The listing works, one object cannot be fetched.
  def list(_prefix, _opts) do
    {:ok,
     [
       %{key: "memory/a.md", size: 1, last_modified: DateTime.utc_now(), etag: nil},
       %{key: "memory/b.md", size: 1, last_modified: DateTime.utc_now(), etag: nil}
     ]}
  end

  def get("memory/a.md", _opts), do: {:ok, "a"}
  def get(_key, _opts), do: {:error, {:http, 500, "InternalError"}}
  def put(_key, _body, _opts), do: raise("a push must never run before a successful pull")
  def delete(_key, _opts), do: raise("a push must never run before a successful pull")
end

defmodule Archeto.PodMode.MemoryMirrorTest.UnsafeKeyStore do
  @moduledoc false
  # The store lists a key pull skips (not a safe relative path); push must keep it.
  def list(_prefix, _opts),
    do:
      {:ok,
       [%{key: "memory/../escape.md", size: 1, last_modified: DateTime.utc_now(), etag: nil}]}

  def put(_key, _body, _opts), do: :ok
  def delete(key, _opts), do: raise("push must not delete #{key}")
end

defmodule Archeto.PodMode.MemoryMirrorTest do
  use ExUnit.Case, async: false

  alias Archeto.ObjectStore
  alias Archeto.ObjectStore.Config
  alias Archeto.PodMode.MemoryMirror
  alias Archeto.PodMode.MemoryMirrorTest.PartialStore
  alias Archeto.PodMode.MemoryMirrorTest.UnreachableStore
  alias Archeto.PodMode.MemoryMirrorTest.UnsafeKeyStore

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "memory")
    store = Path.join(dir, "store")
    File.mkdir_p!(root)
    {:ok, config} = Config.current(env: %{"WARDMAST_OBJECT_STORE_PATH" => store})
    {:ok, root: root, config: config}
  end

  defp remote(config) do
    {:ok, objects} = ObjectStore.list("memory/", config: config)
    Map.new(objects, &{&1.key, &1})
  end

  test "pull/2 restores a lost memory root from the object store", %{root: root, config: config} do
    :ok = ObjectStore.put("memory/shared/a.md", "alpha", config: config)
    :ok = ObjectStore.put("memory/.verdicts/a.json", "{}", config: config)

    assert {:ok, %{pulled: 2}} = MemoryMirror.pull(root, config: config)
    assert File.read!(Path.join(root, "shared/a.md")) == "alpha"
    assert File.read!(Path.join(root, ".verdicts/a.json")) == "{}"
  end

  test "pull/2 never overwrites a newer local file or deletes a local-only one",
       %{root: root, config: config} do
    :ok = ObjectStore.put("memory/a.md", "old remote", config: config)
    File.write!(Path.join(root, "a.md"), "newer local edit")
    File.write!(Path.join(root, "only-local.md"), "x")
    future = System.os_time(:second) + 3600
    File.touch!(Path.join(root, "a.md"), future)

    assert {:ok, %{pulled: 0}} = MemoryMirror.pull(root, config: config)
    assert File.read!(Path.join(root, "a.md")) == "newer local edit"
    assert File.exists?(Path.join(root, "only-local.md"))
  end

  test "push/2 writes new and changed files through and removes deleted ones",
       %{root: root, config: config} do
    File.mkdir_p!(Path.join(root, "shared"))
    File.write!(Path.join(root, "shared/a.md"), "alpha")
    File.write!(Path.join(root, "b.md"), "beta")

    assert {:ok, %{pushed: 2, deleted: 0}} = MemoryMirror.push(root, config: config)
    assert Map.keys(remote(config)) |> Enum.sort() == ["memory/b.md", "memory/shared/a.md"]
    assert {:ok, "alpha"} = ObjectStore.get("memory/shared/a.md", config: config)

    # unchanged: nothing re-uploaded
    assert {:ok, %{pushed: 0, deleted: 0}} = MemoryMirror.push(root, config: config)

    File.write!(Path.join(root, "shared/a.md"), "alpha two")
    File.rm!(Path.join(root, "b.md"))
    assert {:ok, %{pushed: 1, deleted: 1}} = MemoryMirror.push(root, config: config)
    assert {:ok, "alpha two"} = ObjectStore.get("memory/shared/a.md", config: config)
    assert {:error, :not_found} = ObjectStore.get("memory/b.md", config: config)
  end

  test "push/2 skips in-flight temp files", %{root: root, config: config} do
    File.write!(Path.join(root, "a.md.12345.tmp"), "partial")
    File.write!(Path.join(root, "a.md"), "done")
    assert {:ok, %{pushed: 1}} = MemoryMirror.push(root, config: config)
    assert Map.keys(remote(config)) == ["memory/a.md"]
  end

  test "push/2 keeps remote objects whose key pull rejected as unsafe", %{
    root: root,
    config: config
  } do
    File.write!(Path.join(root, "a.md"), "done")

    assert {:ok, %{pushed: 1, deleted: 0}} =
             MemoryMirror.push(root, config: config, object_store: UnsafeKeyStore)
  end

  test "pull/2 fails when any object cannot be fetched, so it never counts as pulled",
       %{root: root, config: config} do
    assert {:error, {"memory/b.md", {:http, 500, _}}} =
             MemoryMirror.pull(root, config: config, object_store: PartialStore)
  end

  describe "the server" do
    test "pulls on start, then writes through on changed/1", %{root: root, config: config} do
      :ok = ObjectStore.put("memory/seed.md", "seeded", config: config)

      pid =
        start_supervised!(
          {MemoryMirror,
           name: :mm_test, root: root, config: config, interval_ms: 3_600_000, debounce_ms: 0}
        )

      # a synchronous round trip: the start-up pull has run
      assert %{pulled?: true} = MemoryMirror.state(pid)
      assert File.read!(Path.join(root, "seed.md")) == "seeded"

      File.write!(Path.join(root, "new.md"), "fresh")
      MemoryMirror.changed(pid)
      assert %{pushes: 1} = MemoryMirror.flush(pid)
      assert {:ok, "fresh"} = ObjectStore.get("memory/new.md", config: config)
    end

    test "a failed pull blocks pushing, so an empty root can never wipe the store",
         %{root: root, config: config} do
      :ok = ObjectStore.put("memory/precious.md", "keep me", config: config)

      pid =
        start_supervised!(
          {MemoryMirror,
           name: :mm_fail,
           root: root,
           config: config,
           object_store: UnreachableStore,
           interval_ms: 3_600_000,
           debounce_ms: 0}
        )

      assert %{pulled?: false} = MemoryMirror.state(pid)
      assert %{pushes: 0} = MemoryMirror.flush(pid)
      assert {:ok, "keep me"} = ObjectStore.get("memory/precious.md", config: config)
    end

    test "a partial pull leaves pulled? false and never pushes or deletes",
         %{root: root, config: config} do
      pid =
        start_supervised!(
          {MemoryMirror,
           name: :mm_partial,
           root: root,
           config: config,
           object_store: PartialStore,
           interval_ms: 3_600_000,
           debounce_ms: 0}
        )

      assert %{pulled?: false} = MemoryMirror.state(pid)
      assert %{pulled?: false, pushes: 0} = MemoryMirror.flush(pid)
    end

    test "changed/0 with no server running is a no-op" do
      assert :ok = MemoryMirror.changed()
    end
  end
end
