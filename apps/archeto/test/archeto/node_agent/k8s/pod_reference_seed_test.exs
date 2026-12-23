defmodule Archeto.NodeAgent.K8s.PodReferenceSeedTest do
  @moduledoc """
  bd-yonpn9 (A2): the `seed` script's reference repos, run with the host's `sh`
  against the controller's real `:9444` listener, as `pod_runtime_test.exs` runs
  the rest of it: each archive is downloaded under the pod's control certificate,
  checked and unpacked into the `work` volume, and a tampered or truncated one
  fails the init container, so the agent never starts.
  """
  use ExUnit.Case, async: false

  alias Archeto.NodeAgent.{Config, References}
  alias Archeto.NodeAgent.PodRuntimeHarness, as: H
  alias Archeto.Test.GitFixture
  alias Archeto.Test.ReferenceTree
  alias Archeto.Worker.ReferenceArchive
  alias Archeto.Worker.ReferenceMounts

  @moduletag :capture_log
  # Linux-only: the pod init-container scripts (priv/k8s_pod) use GNU coreutils flags
  # and only run in the Linux worker image.
  @moduletag :linux

  # Names a git tree can hold that a shell or a `tar` listing could trip over.
  @odd ["a file.md", "-dash", "line\nbreak", "ünïcode", "quote'\"", String.duplicate("n", 200)]

  setup ctx do
    # Not ExUnit's `:tmp_dir`, which is reused by name: a run whose read-only trees
    # were left behind must not fail the next one.
    tmp = Path.join(System.tmp_dir!(), "pod-ref-seed-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)

    on_exit(fn -> ReferenceArchive.remove(tmp) end)
    fixture = H.fixture!(tmp)
    tree = if ctx[:archive] == :a1, do: a1_tree!(tmp), else: honest_tree!(tmp)
    archives = archives!(tmp, tree, ctx[:archive] || :honest)
    fixture = Map.put(fixture, :references, archives)
    channel = H.start!(tmp, fixture, H.reference_spec(ctx[:names] || ["0-specs"]))

    dirs = %{
      run: Path.join(tmp, "run"),
      work: Path.join(tmp, "work"),
      tmp: Path.join(tmp, "scratch")
    }

    Enum.each(Map.values(dirs), &File.mkdir_p!/1)

    env = [
      {"ARB_RUN_DIR", dirs.run},
      {"ARB_CA_FILE", channel.ca_file},
      {"ARB_WORK_ROOT", dirs.work},
      {"ARB_BRIDGE_ADDR", "localhost"},
      {"ARB_CHANNEL_PORT", Integer.to_string(channel.port)},
      {"ARB_BOOT_NONCE", channel.nonce},
      {"ARB_RUN", H.run_id()},
      {"ARB_SEED_LAYER", Path.join(tmp, "no-seed-layer")},
      {"ARB_BIN_DIR", Path.dirname(H.script("seed"))},
      {"ARB_SEED_RETRY_SLEEP_S", "0"},
      {"TMPDIR", dirs.tmp},
      {"HOME", dirs.tmp}
    ]

    %{dirs: dirs, env: env, tree: tree, archives: archives, refs: Path.join(dirs.work, "refs")}
  end

  # Acceptance: the A1 test repo is one tree wherever the run is. The host and local
  # podman read the primary's mount itself; a machine node and a pod read what was
  # packed from it.
  @tag archive: :a1
  test "the A1 test repo is the same tree on the host, a machine node and a pod", ctx do
    host = ReferenceTree.snapshot(ctx.tree)
    paths = Enum.map(host, &elem(&1, 0))
    # links came out of the build as text files, the submodule as an empty directory
    assert "secret.txt" in paths and "docs/link-out" in paths and "vendor/sub" in paths
    assert Enum.all?(host, &(elem(&1, 1) in [:regular, :directory]))

    assert {_out, 0} = seed(ctx.env)
    assert ReferenceTree.snapshot(Path.join(ctx.refs, "0-specs")) == host

    config = %Config{node_home: "/nonexistent", credential: "arbn_x.y", primary_url: "http://p"}
    fetch = fn _config, _run, _name, dest -> File.cp(ctx.archives["0-specs"], dest) end
    run_dir = Path.join(ctx.dirs.run, "node")
    mount = %{kind: "reference", name: "0-specs", path: ctx.tree}

    assert {:ok, [{node_dir, path}]} =
             References.seed(config, "r1", [mount], run_dir, reference_fun: fetch)

    assert path == ctx.tree
    assert ReferenceTree.snapshot(node_dir) == host
  end

  # `ReferenceMounts.build/3` of the §2.3 repo: what the host itself mounts.
  defp a1_tree!(tmp) do
    fx = GitFixture.forge_and_checkout(%{"README.md" => "readme\n"})
    ReferenceTree.tricky_repo!(fx)
    previous = Application.fetch_env(:archeto, :worktree_root)
    Application.put_env(:archeto, :worktree_root, Path.join(tmp, "worktrees"))

    on_exit(fn ->
      case previous do
        {:ok, v} -> Application.put_env(:archeto, :worktree_root, v)
        :error -> Application.delete_env(:archeto, :worktree_root)
      end
    end)

    repo_path = fn "specs" -> fx.checkout end
    entry = %{repo: "specs", ref: "main", source: :ticket}
    {:ok, mounts} = ReferenceMounts.resolve([entry], repo_path)
    {:ok, [%{mount_path: dir}]} = ReferenceMounts.build("bd-1", mounts, repo_path)
    dir
  end

  defp honest_tree!(tmp) do
    root = Path.join(tmp, "tree")
    File.mkdir_p!(Path.join(root, "docs"))
    File.mkdir_p!(Path.join(root, "vendor/sub"))
    File.write!(Path.join(root, "README.md"), "readme\r\n")
    File.write!(Path.join(root, "docs/bytes"), <<0, 255, 10>>)
    Enum.each(@odd, &File.write!(Path.join(root, "docs/" <> &1), &1))
    ReferenceTree.freeze!(root)
    root
  end

  defp archives!(tmp, tree, kind) do
    path = Path.join(tmp, "0-specs.tar.gz")
    :ok = ReferenceArchive.pack(tree, path)
    tamper!(tmp, path, kind)
    %{"0-specs" => path, "1-client" => path}
  end

  defp tamper!(_tmp, _path, kind) when kind in [:honest, :a1], do: :ok

  defp tamper!(tmp, path, :symlink) do
    src = Path.join(tmp, "evil")
    File.mkdir_p!(src)
    File.write!(Path.join(src, "a"), "a")
    File.ln_s!(Path.join(tmp, "work/wt"), Path.join(src, "out"))
    ReferenceTree.tar!(src, path)
  end

  defp tamper!(tmp, path, :hard_link) do
    src = Path.join(tmp, "hard")
    File.mkdir_p!(src)
    File.write!(Path.join(src, "a"), "a")
    File.ln!(Path.join(src, "a"), Path.join(src, "b"))
    ReferenceTree.tar!(src, path)
  end

  # The transfer broke: half a gzip stream.
  defp tamper!(_tmp, path, :truncated) do
    bytes = File.read!(path)
    File.write!(path, binary_part(bytes, 0, div(byte_size(bytes), 2)))
  end

  # A whole gzip stream of half a tar.
  defp tamper!(_tmp, path, :truncated_tar) do
    tar = :zlib.gunzip(File.read!(path))
    File.write!(path, :zlib.gzip(binary_part(tar, 0, 1_200)))
  end

  defp tamper!(_tmp, path, :empty), do: File.write!(path, "")

  defp seed(env),
    do:
      System.cmd(H.shell(), [H.script("seed")],
        env: H.scrub_pod_env() ++ env,
        stderr_to_stdout: true
      )

  @tag names: ["0-specs", "1-client"]
  test "unpacks each into the work volume with the primary's paths, bytes and modes", ctx do
    assert {out, 0} = seed(ctx.env)
    assert out =~ "seeded"
    assert_received {:primary, :reference, "run-1", "0-specs"}
    assert_received {:primary, :reference, "run-1", "1-client"}

    for name <- ["0-specs", "1-client"] do
      assert ReferenceTree.snapshot(Path.join(ctx.refs, name)) ==
               ReferenceTree.snapshot(ctx.tree)
    end

    # outside the tree the snapshotter bundles, and no archive left behind
    assert File.ls!(Path.join(ctx.dirs.work, "wt")) |> Enum.sort() ==
             [".git", "README.md", "lib", "run.sh"]

    assert Enum.sort(File.ls!(ctx.refs)) == ["0-specs", "1-client"]
    assert Path.wildcard(Path.join(ctx.dirs.work, "reference*")) == []
  end

  for {kind, reason} <- [
        symlink: "not a regular file or a directory",
        hard_link: "not a regular file or a directory",
        truncated: "is not a whole tar.gz",
        truncated_tar: "is not a whole tar.gz",
        empty: "is not a whole tar.gz"
      ] do
    @tag archive: kind
    test "a #{kind} archive fails the seed and leaves no tree", ctx do
      assert {out, code} = seed(ctx.env)
      assert code != 0
      assert out =~ unquote(reason)
      refute out =~ "seeded"
      refute File.exists?(Path.join(ctx.refs, "0-specs"))
    end
  end

  @tag names: ["2-unpinned"]
  test "a reference the primary does not serve fails the seed with its refusal", ctx do
    assert {out, 75} = seed(ctx.env)
    assert out =~ "the reference 2-unpinned was refused (status 404)"
  end
end
