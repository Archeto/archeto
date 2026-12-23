defmodule Archeto.Test.ReferenceTree do
  @moduledoc """
  Comparing the copies of a reference mount (bd-yonpn9): every placement must see
  the same paths, bytes and modes.
  """

  alias Archeto.Test.GitFixture

  @lfs "version https://git-lfs.github.com/spec/v1\noid sha256:abc\nsize 12\n"

  @doc "The LFS pointer `tricky_repo!/1` commits."
  @spec lfs_pointer() :: String.t()
  def lfs_pointer, do: @lfs

  @doc """
  Commit the §2.3 repo to a `GitFixture.forge_and_checkout/1`: attributes that
  change what `git archive` or a checkout writes, links, a submodule and an LFS
  pointer.
  """
  @spec tricky_repo!(map()) :: %{sha: String.t(), sub: String.t()}
  def tricky_repo!(%{seed: seed}) do
    files = %{
      ".gitattributes" =>
        "secret.txt export-ignore\nversion.txt export-subst\ncrlf.txt eol=crlf\nident.txt ident\n",
      "secret.txt" => "kept\n",
      "version.txt" => "$Format:%H$\n",
      "crlf.txt" => "one\ntwo\n",
      "ident.txt" => "$Id$\n",
      "docs/a.md" => "a\n",
      "big.bin" => @lfs,
      "run.sh" => "#!/bin/sh\n"
    }

    for {path, content} <- files do
      full = Path.join(seed, path)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, content)
    end

    File.chmod!(Path.join(seed, "run.sh"), 0o755)
    File.ln_s!("a.md", Path.join(seed, "docs/link-in"))
    File.ln_s!("../../etc/passwd", Path.join(seed, "docs/link-out"))
    GitFixture.git!(seed, ["add", "-A"])

    sub = GitFixture.git!(seed, ["rev-parse", "HEAD"])
    GitFixture.git!(seed, ["update-index", "--add", "--cacheinfo", "160000,#{sub},vendor/sub"])
    GitFixture.git!(seed, ["commit", "-q", "-m", "tricky"])
    GitFixture.git!(seed, ["push", "-q", "origin", "main"])
    %{sha: GitFixture.git!(seed, ["rev-parse", "HEAD"]), sub: sub}
  end

  @doc "Every entry under `root` (and `root` itself) as `{path, type, mode, bytes}`, sorted."
  @spec snapshot(Path.t()) :: [{String.t(), atom(), non_neg_integer(), binary() | nil}]
  def snapshot(root), do: root |> walk("") |> Enum.sort()

  defp walk(root, rel) do
    full = if rel == "", do: root, else: root <> "/" <> rel
    %File.Stat{type: type, mode: mode} = File.lstat!(full)
    # Permission bits: setgid is inherited from whatever directory holds the copy.
    entry = {rel, type, Bitwise.band(mode, 0o777), if(type == :regular, do: File.read!(full))}

    case type do
      :directory ->
        children =
          full
          |> names!()
          |> Enum.flat_map(&walk(root, if(rel == "", do: &1, else: rel <> "/" <> &1)))

        [entry | children]

      _ ->
        [entry]
    end
  end

  # The names as the bytes on disk, whatever the VM's filename encoding (a test
  # VM without a UTF-8 locale lists non-ASCII names wrongly with `File.ls/1`).
  defp names!(dir) do
    {:ok, names} = :file.list_dir_all(dir)

    Enum.map(names, fn
      name when is_binary(name) -> name
      chars -> :unicode.characters_to_binary(chars, :unicode, :file.native_name_encoding())
    end)
  end

  @doc "Give a tree the modes `ReferenceMounts.build/3` gives it."
  @spec freeze!(Path.t()) :: :ok
  def freeze!(root) do
    {_, 0} = System.cmd("chmod", ["-R", "a-wx,a+rX", root], stderr_to_stdout: true)
    :ok
  end

  @doc "A tar.gz of whatever is in `dir`, links and all: what a tampering primary could send."
  @spec tar!(Path.t(), Path.t()) :: Path.t()
  def tar!(dir, dest) do
    {_, 0} = System.cmd("tar", ["-C", dir, "-czf", dest, "."], stderr_to_stdout: true)
    dest
  end
end
