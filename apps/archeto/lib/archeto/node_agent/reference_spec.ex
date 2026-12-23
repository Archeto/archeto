defmodule Archeto.NodeAgent.ReferenceSpec do
  @moduledoc """
  What a `"reference"` mount may say (bd-yonpn9,
  `docs/design/story-planning-support.md` §2.5): a read-only copy of another
  repository at a pinned commit, which the node or the pod downloads by `name`
  and mounts at `path`. One set of rules for `Archeto.NodeAgent.RunSpec`,
  `Archeto.NodeAgent.K8s.PodSpec`, the pod channel and the node's download.

  The `name` is a directory name and a URL segment (`<index>-<repo>`, as
  `Archeto.Worker.ReferenceMounts` writes it), so it has no separator. The
  `sha` and `subpath` say what is in the mount; the storage is the node's own.
  """

  @max_mounts 16

  # A file name; the sanitised repo key after the index has no `/`.
  @name_re ~r/\A[0-9]{1,2}-[A-Za-z0-9_.-]+\z/
  @max_name_bytes 255
  @sha_re ~r/\A([0-9a-f]{40}|[0-9a-f]{64})\z/
  @max_subpath_bytes 4096

  @doc "How many reference mounts one run may carry."
  @spec max_mounts() :: pos_integer()
  def max_mounts, do: @max_mounts

  @spec name?(term()) :: boolean()
  def name?(name) when is_binary(name),
    do: byte_size(name) <= @max_name_bytes and Regex.match?(@name_re, name)

  def name?(_), do: false

  @spec sha?(term()) :: boolean()
  def sha?(sha) when is_binary(sha), do: Regex.match?(@sha_re, sha)
  def sha?(_), do: false

  @doc "`nil`, or a repo-relative folder with no `..`, `.git` or empty component."
  @spec subpath?(term()) :: boolean()
  def subpath?(nil), do: true

  def subpath?(subpath) when is_binary(subpath) do
    byte_size(subpath) <= @max_subpath_bytes and
      not String.contains?(subpath, ["\0", "\n", "\r"]) and
      subpath
      |> :binary.split("/", [:global])
      |> Enum.all?(fn
        part when part in ["", ".", ".."] -> false
        part -> String.downcase(part, :ascii) != ".git"
      end)
  end

  def subpath?(_), do: false

  @doc "Whether `path` is the worktree, inside it, or a directory holding it."
  @spec overlaps?(String.t(), String.t()) :: boolean()
  def overlaps?(path, worktree),
    do: under?(path, worktree) or under?(worktree, path)

  defp under?(path, root),
    do: path == root or String.starts_with?(path, String.trim_trailing(root, "/") <> "/")
end
