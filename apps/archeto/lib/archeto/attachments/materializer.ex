defmodule Archeto.Attachments.Materializer do
  @moduledoc """
  Hands a ticket's attachments to its worker as files (bd-0vq96f).

  An operator attaches a design kit (fonts, SVG, an `.ico`, CSS, Markdown, ...) to a
  ticket; the worker needs those bytes on disk. Two read paths, both on the worker's
  own ticket only:

    * **MCP**: `ticket_attachment_get` returns an attachment's bytes as base64 with
      its sha256. Works anywhere the worker can reach the MCP server, including a
      pod or a cluster node that cannot see the dashboard.
    * **Materialise** (this module, opt-in): at dispatch, every attachment is written
      under `.arbiter/attachments/<path>` in the worktree, where `<path>` is the
      attachment's relative `path` (else its `filename`). `.arbiter/*` is excluded
      from git when the worktree is provisioned
      (`Archeto.MCP.AgentConfig.exclude_arbiter_dir/1`) and the commit gate refuses
      `.arbiter/attachments/` in a commit, so the copy is never committed.

  Materialising is **off by default**. Turn it on for every dispatch with
  `config :archeto, :attachments, materialize: true`, or per dispatch with the
  `:materialize_attachments` option. It never applies to a run placed on a node
  (`:node`): that run works in the node's own checkout, not this worktree, so it
  reads through MCP.

  Each file's bytes are re-hashed against the sha256 recorded at attach time; a
  mismatch, a pruned row or an unsafe path is skipped and reported in `:skipped`,
  never written. The directory is replaced wholesale on every dispatch, so a stale
  file from an earlier round does not survive.
  """

  alias Archeto.Attachments

  @dir ".arbiter/attachments"
  # How many entries the worker prompt names before it says "and N more".
  @listed 40

  @type info :: %{
          dir: String.t(),
          count: non_neg_integer(),
          files: [map()],
          skipped: [map()]
        }

  @doc "The worktree-relative directory the files are written under."
  @spec dir() :: String.t()
  def dir, do: @dir

  @doc """
  Whether a dispatch with `opts` materialises attachments: the per-dispatch
  `:materialize_attachments` option wins, else `config :archeto, :attachments,
  materialize:`; never when the run is placed on a node.
  """
  @spec enabled?(keyword()) :: boolean()
  def enabled?(opts) do
    cond do
      Keyword.get(opts, :node) != nil ->
        false

      Keyword.has_key?(opts, :materialize_attachments) ->
        Keyword.get(opts, :materialize_attachments) == true

      true ->
        :archeto |> Application.get_env(:attachments, []) |> Keyword.get(:materialize) == true
    end
  end

  @doc """
  Write `task_id`'s live attachments into `worktree` under `.arbiter/attachments/`.
  Returns the files written and any skipped (`:pruned`, `:missing`, `:integrity`,
  `:unsafe_path`). Oldest first, so a later attachment at the same path wins.
  """
  @spec run(String.t(), Path.t()) :: {:ok, info()} | {:error, term()}
  def run(task_id, worktree) when is_binary(task_id) and is_binary(worktree) do
    rows = Attachments.list(task_id)
    target = Path.join(worktree, @dir)

    if rows == [] do
      {:ok, %{dir: @dir, count: 0, files: [], skipped: []}}
    else
      with :ok <- reset(target) do
        {written, skipped} = Enum.reduce(rows, {%{}, []}, &write_into(&1, &2, target))

        files = written |> Map.values() |> Enum.sort_by(& &1.path)
        {:ok, %{dir: @dir, count: length(files), files: files, skipped: Enum.reverse(skipped)}}
      end
    end
  end

  defp write_into(att, {written, skipped}, target) do
    case write_one(att, target) do
      {:ok, entry} -> {Map.put(written, entry.path, entry), skipped}
      {:skip, reason} -> {written, [%{id: att.id, reason: reason} | skipped]}
    end
  end

  @doc """
  What the worker prompt is told about a ticket's attachments, or `nil` when it has
  none. Materialises first when `enabled?/1`; otherwise only lists them, so the
  worker knows to call `ticket_attachment_get`. Best-effort: a write failure leaves
  the list and drops the directory claim.
  """
  @spec context(String.t(), Path.t() | nil, keyword()) :: map() | nil
  def context(task_id, worktree, opts) when is_binary(task_id) do
    case Attachments.list(task_id) |> Enum.reject(& &1.pruned_at) do
      [] ->
        nil

      rows ->
        materialized =
          if is_binary(worktree) and enabled?(opts) do
            case run(task_id, worktree) do
              {:ok, info} -> info
              {:error, _} -> nil
            end
          end

        entries = rows |> Enum.map(&entry/1) |> Enum.take(@listed)

        %{
          count: length(rows),
          entries: entries,
          more: max(length(rows) - @listed, 0),
          materialized_dir: materialized && materialized.dir
        }
    end
  end

  defp entry(att) do
    %{
      id: att.id,
      path: att.path || att.filename || "#{String.slice(att.sha256, 0, 12)}",
      kind: att.kind,
      byte_size: att.byte_size
    }
  end

  defp reset(target) do
    with {:ok, _} <- File.rm_rf(target), do: File.mkdir_p(target)
  end

  defp write_one(att, target) do
    with {:ok, data, sha} <- Attachments.fetch(att),
         {:ok, rel} <- relative_path(att),
         dest = Path.join(target, rel),
         :ok <- File.mkdir_p(Path.dirname(dest)),
         :ok <- File.write(dest, data) do
      {:ok, %{id: att.id, path: rel, sha256: sha, byte_size: byte_size(data)}}
    else
      {:error, reason} when reason in [:pruned, :missing, :integrity, :unsafe_path] ->
        {:skip, reason}

      {:error, _} ->
        {:skip, :write_failed}
    end
  end

  # The recorded relative path (validated on the way in, re-checked here because a
  # row can be edited out of band), else the display name, else the hash.
  defp relative_path(att) do
    name = att.path || att.filename || "#{String.slice(att.sha256, 0, 12)}.#{ext(att)}"

    case Path.safe_relative(name) do
      {:ok, rel} when rel != "" -> {:ok, rel}
      _ -> {:error, :unsafe_path}
    end
  end

  defp ext(%{kind: "image", content_type: "image/png"}), do: "png"
  defp ext(%{kind: "image", content_type: "image/webp"}), do: "webp"
  defp ext(%{kind: "image", content_type: "image/jpeg"}), do: "jpg"
  defp ext(_), do: "bin"
end
