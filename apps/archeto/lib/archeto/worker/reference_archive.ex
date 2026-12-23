defmodule Archeto.Worker.ReferenceArchive do
  @moduledoc """
  A built reference mount as a tar.gz, for a machine node or a cluster pod
  (bd-yonpn9, `docs/design/story-planning-support.md` §2.5).

  The primary packs the very directory it built (`Archeto.Worker.ReferenceMounts`),
  so every placement gets the same tree. A node unpacks it here; a pod's `seed`
  script (`priv/k8s_pod/seed`) does the same checks in shell.

  `unpack/2` treats the archive as untrusted: only regular files and
  directories may be in it (an honest tree has nothing else: links become text
  files on the primary), a broken or truncated one is an error, and nothing is
  left behind when it is refused. What it writes has the modes of the
  primary's tree: files `0444`, directories `0555`.

  The names in a tree are whatever bytes git holds, and an Erlang VM that was
  started without a UTF-8 locale cannot list them faithfully, so nothing here
  walks the tree in Elixir: `tar` and `chmod -R` do.
  """

  alias Archeto.Worker.ReleaseEnv

  # macOS `tar` would otherwise add an AppleDouble twin for a file with xattrs.
  @env [{"COPYFILE_DISABLE", "1"}]

  # Directories `0555`, files `0444`, whatever the archive said.
  @frozen "a-wxst,a+rX"

  # The end-of-archive marker: two zero blocks.
  @end_bytes 1_024

  @doc "Write the tar.gz of the contents of `dir` to `dest`."
  @spec pack(Path.t(), Path.t()) :: :ok | {:error, term()}
  def pack(dir, dest) do
    with true <- File.dir?(dir) || {:error, :no_tree},
         {:ok, _} <- run("tar", ["-C", dir, "-czf", dest, "."]) do
      :ok
    else
      {:error, _} = error ->
        _ = File.rm(dest)
        error
    end
  end

  @doc "Unpack `archive` into `dest`, replacing what is there."
  @spec unpack(Path.t(), Path.t()) :: :ok | {:error, term()}
  def unpack(archive, dest) do
    remove(dest)

    with :ok <- only_files_and_dirs(archive),
         :ok <- whole_tar(archive),
         :ok <- File.mkdir_p(dest),
         {:ok, _} <- run("tar", ["-C", dest, "-xzf", archive, "--no-same-owner"]),
         {:ok, _} <- run("chmod", ["-R", @frozen, dest]) do
      :ok
    else
      {:error, _} = error ->
        remove(dest)
        error
    end
  end

  @doc "Delete `path`, a tree with read-only directories in it, or nothing."
  @spec remove(Path.t()) :: :ok
  def remove(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} ->
        _ = run("chmod", ["-R", "u+w", path])
        _ = File.rm_rf(path)
        :ok

      {:ok, _} ->
        _ = File.rm(path)
        :ok

      {:error, _} ->
        :ok
    end
  end

  # The listing is checked before anything is written. Its first column is the
  # entry's type, and `tar` escapes a newline in a name, so a name cannot forge a
  # line. A listing that fails is a broken or truncated archive.
  defp only_files_and_dirs(archive) do
    with {:ok, listing} <- run("tar", ["-tvzf", archive]) do
      listing
      |> :binary.split("\n", [:global, :trim_all])
      |> Enum.all?(fn line -> :binary.first(line) in [?-, ?d] end)
      |> case do
        true -> :ok
        false -> {:error, :unsafe_entry}
      end
    end
  end

  # `tar` accepts an archive cut between two entries, so a whole one is one that
  # ends with the two zero blocks that close a tar (and are padded to a record).
  defp whole_tar(archive) do
    tail =
      archive
      |> File.stream!(65_536, [:compressed])
      |> Enum.reduce(<<>>, fn chunk, tail -> last(tail <> chunk, @end_bytes) end)

    if tail == <<0::size(@end_bytes * 8)>>, do: :ok, else: {:error, :truncated}
  rescue
    e in [File.Error, IO.StreamError] -> {:error, {:unreadable, Exception.message(e)}}
  end

  defp last(bytes, n) when byte_size(bytes) <= n, do: bytes
  defp last(bytes, n), do: binary_part(bytes, byte_size(bytes) - n, n)

  defp run(command, args) do
    case ReleaseEnv.cmd(command, args, env: @env, stderr_to_stdout: true) do
      {out, 0} -> {:ok, out}
      {out, status} -> {:error, {:command_failed, command, status, head(out)}}
    end
  rescue
    e in ErlangError -> {:error, {:unavailable, command, Exception.message(e)}}
  end

  defp head(out), do: binary_part(out, 0, min(byte_size(out), 500))
end
