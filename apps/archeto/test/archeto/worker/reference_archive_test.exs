defmodule Archeto.Worker.ReferenceArchiveTest do
  @moduledoc """
  bd-yonpn9 (A2): the tar.gz of a built reference tree, and the checked unpack a
  machine node does of it (`docs/design/story-planning-support.md` §2.5).
  """
  use ExUnit.Case, async: true

  alias Archeto.Test.ReferenceTree
  alias Archeto.Worker.ReferenceArchive

  setup do
    dir = Path.join(System.tmp_dir!(), "ref-archive-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> ReferenceArchive.remove(dir) end)
    %{dir: dir}
  end

  # A tree as `ReferenceMounts.build/3` leaves it: files 0444, directories 0555.
  defp tree!(dir) do
    root = Path.join(dir, "tree")
    long = String.duplicate("n", 150)
    File.mkdir_p!(Path.join(root, "docs/deep"))
    File.mkdir_p!(Path.join(root, "vendor/sub"))

    for {path, body} <- [
          {"README.md", "readme\n"},
          {"docs/a file.md", "one\r\ntwo\n"},
          {"docs/deep/#{long}", <<0, 1, 2, 255>>},
          {"docs/deep/ünïcode -dash", "x"},
          {"docs/empty", ""},
          {".hidden", "h"}
        ] do
      File.write!(Path.join(root, path), body)
    end

    ReferenceTree.freeze!(root)
    root
  end

  test "pack and unpack give the same paths, bytes and modes", %{dir: dir} do
    root = tree!(dir)
    archive = Path.join(dir, "ref.tar.gz")
    dest = Path.join(dir, "out")

    assert :ok = ReferenceArchive.pack(root, archive)
    assert :ok = ReferenceArchive.unpack(archive, dest)

    assert ReferenceTree.snapshot(dest) == ReferenceTree.snapshot(root)
  end

  test "unpack replaces what an earlier unpack left, read-only as it is", %{dir: dir} do
    root = tree!(dir)
    archive = Path.join(dir, "ref.tar.gz")
    dest = Path.join(dir, "out")
    :ok = ReferenceArchive.pack(root, archive)

    assert :ok = ReferenceArchive.unpack(archive, dest)
    assert :ok = ReferenceArchive.unpack(archive, dest)
    assert ReferenceTree.snapshot(dest) == ReferenceTree.snapshot(root)
  end

  test "an archive with a symlink is refused and leaves nothing", %{dir: dir} do
    src = Path.join(dir, "evil")
    File.mkdir_p!(src)
    File.write!(Path.join(src, "a"), "a")
    File.ln_s!("/etc/passwd", Path.join(src, "link"))
    archive = ReferenceTree.tar!(src, Path.join(dir, "evil.tar.gz"))
    dest = Path.join(dir, "out")

    assert {:error, :unsafe_entry} = ReferenceArchive.unpack(archive, dest)
    refute File.exists?(dest)
  end

  test "an archive with a hard link is refused", %{dir: dir} do
    src = Path.join(dir, "hard")
    File.mkdir_p!(src)
    File.write!(Path.join(src, "a"), "a")
    File.ln!(Path.join(src, "a"), Path.join(src, "b"))
    archive = ReferenceTree.tar!(src, Path.join(dir, "hard.tar.gz"))
    dest = Path.join(dir, "out")

    assert {:error, :unsafe_entry} = ReferenceArchive.unpack(archive, dest)
    refute File.exists?(dest)
  end

  test "a truncated archive is refused and leaves nothing", %{dir: dir} do
    root = tree!(dir)
    whole = Path.join(dir, "ref.tar.gz")
    :ok = ReferenceArchive.pack(root, whole)
    bytes = File.read!(whole)

    for keep <- [0, 10, div(byte_size(bytes), 2), byte_size(bytes) - 4] do
      cut = Path.join(dir, "cut-#{keep}.tar.gz")
      File.write!(cut, binary_part(bytes, 0, keep))
      dest = Path.join(dir, "out-#{keep}")

      assert {:error, _} = ReferenceArchive.unpack(cut, dest)
      refute File.exists?(dest)
    end
  end

  # A whole gzip stream of half a tar: `tar` alone accepts one cut between two
  # entries, so the closing zero blocks are required.
  test "a tar cut short before it was compressed is refused", %{dir: dir} do
    root = tree!(dir)
    whole = Path.join(dir, "ref.tar.gz")
    :ok = ReferenceArchive.pack(root, whole)
    tar = :zlib.gunzip(File.read!(whole))

    for keep <- [512, 1_024, 1_200, 2_048, 4_096] do
      cut = Path.join(dir, "cut-#{keep}.tar.gz")
      File.write!(cut, :zlib.gzip(binary_part(tar, 0, keep)))
      dest = Path.join(dir, "out-#{keep}")

      assert {:error, _} = ReferenceArchive.unpack(cut, dest), "kept #{keep} bytes"
      refute File.exists?(dest)
    end
  end

  test "packing a tree that is not there is an error", %{dir: dir} do
    assert {:error, _} =
             ReferenceArchive.pack(Path.join(dir, "nope"), Path.join(dir, "nope.tar.gz"))
  end
end
