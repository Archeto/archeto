defmodule Archeto.Attachments.BlobStore do
  @moduledoc """
  Where attachment bytes live (K8S-9, design bd-1ox9yn §2 row 6 and §4.2).

  Attachments are content-addressed. The object-store key is
  `attachments/<workspace_id>/<sha256>.<ext>` (`key/3`); the database row already
  holds the workspace, sha and type, so there is no schema change.

  ## Two modes

    * **Local backend** (the default, `Archeto.ObjectStore.Local`): the file under
      `Archeto.Attachments.root/0` *is* the store. Nothing here touches
      `Archeto.ObjectStore`; paths and behaviour are what they were before.
    * **S3 backend**: the object store is the durable copy and the local file is a
      read-through cache on the cache volume.
        * `write/3` puts to the store first (skipped when the object is already
          there, as content addressing makes it identical), then fills the cache.
        * `read/2` serves a warm file, and on a miss fetches from the store and
          fills the cache.
        * `delete/2` removes the object and the cached file (the retention sweep's
          delete).
        * After a cache fill the cache is trimmed least-recently-used first to
          `cache_max_bytes` (default 1 GiB). A file is evicted only once the store
          confirms it holds the object, so a blob that was never uploaded (one
          written before the store was configured, until `migrate/1` runs) is
          never lost to eviction.

  `migrate/1` is the one-shot copy of existing local blobs into the store; it
  skips objects already present, so re-running it converges.

  Settings, under `config :archeto, :attachments`: `:cache_max_bytes` and, as a
  test seam, `:object_store` (a ready `%Archeto.ObjectStore.Config{}`).
  """

  require Logger

  alias Archeto.ObjectStore
  alias Archeto.ObjectStore.Config

  @default_cache_max_bytes 1_073_741_824

  @doc "The object-store key of a blob."
  @spec key(String.t(), String.t(), String.t()) :: String.t()
  def key(workspace_id, sha, ext), do: "attachments/#{workspace_id}/#{sha}.#{ext}"

  @doc "True when the configured store is remote, so local files are only a cache."
  @spec remote?() :: boolean()
  def remote? do
    match?({:ok, %Config{backend: :s3}}, ObjectStore.config(store_opts()))
  end

  @doc "Store `data` for `key`, with `path` as the local file."
  @spec write(String.t(), String.t(), binary()) :: :ok | {:error, term()}
  def write(path, key, data) do
    if remote?() do
      with :ok <- ensure_stored(key, data) do
        # The store has it; a failed cache fill is not a failed write.
        if not File.exists?(path), do: _ = write_file(path, data)
        trim_cache(path)
        :ok
      end
    else
      if File.exists?(path), do: :ok, else: write_file(path, data)
    end
  end

  @doc "The bytes for `key`: the local file, else (remote mode) the store, filling the cache."
  @spec read(String.t(), String.t()) :: {:ok, binary()} | {:error, :missing}
  def read(path, key) do
    case File.read(path) do
      {:ok, data} ->
        if remote?(), do: _ = File.touch(path)
        {:ok, data}

      {:error, _} ->
        read_through(path, key)
    end
  end

  @doc "Delete the blob from the local file and, in remote mode, the store."
  @spec delete(String.t(), String.t()) :: :ok
  def delete(path, key) do
    _ = File.rm(path)

    if remote?() do
      case ObjectStore.delete(key, store_opts()) do
        :ok -> :ok
        {:error, reason} -> Logger.warning("attachment object delete failed: #{inspect(reason)}")
      end
    end

    :ok
  end

  @doc """
  Copy every blob under `root` into the store. Idempotent: an object already
  stored is left alone. Returns `{:ok, %{copied: n, skipped: n, failed: n}}`, or
  `{:error, :local_backend}` when the store is not remote (nothing to copy to).
  """
  @spec migrate(String.t()) ::
          {:ok,
           %{copied: non_neg_integer(), skipped: non_neg_integer(), failed: non_neg_integer()}}
          | {:error, :local_backend}
  def migrate(root) do
    if remote?() do
      totals =
        root
        |> local_blobs()
        |> Enum.reduce(%{copied: 0, skipped: 0, failed: 0}, fn {path, key}, acc ->
          bump(acc, copy_one(path, key))
        end)

      {:ok, totals}
    else
      {:error, :local_backend}
    end
  end

  defp bump(acc, outcome), do: Map.update!(acc, outcome, &(&1 + 1))

  defp copy_one(path, key) do
    case ObjectStore.head(key, store_opts()) do
      {:ok, _} ->
        :skipped

      {:error, :not_found} ->
        with {:ok, data} <- File.read(path),
             :ok <- ObjectStore.put(key, data, store_opts()) do
          :copied
        else
          _ -> :failed
        end

      {:error, _} ->
        :failed
    end
  end

  # `<root>/<ws>/<sha[0:2]>/<sha>.<ext>`; temp files (`….tmp`) are not blobs.
  defp local_blobs(root) do
    root
    |> Path.join("*/*/*")
    |> Path.wildcard()
    |> Enum.flat_map(fn path ->
      [ws_dir, _shard, file] = path |> Path.split() |> Enum.take(-3)

      case Regex.run(~r/\A([0-9a-f]{64})\.([a-z0-9]+)\z/, file) do
        [_, sha, ext] -> [{path, key(ws_dir, sha, ext)}]
        _ -> []
      end
    end)
  end

  defp ensure_stored(key, data) do
    case ObjectStore.head(key, store_opts()) do
      {:ok, _} ->
        :ok

      {:error, :not_found} ->
        put_remote(key, data)

      {:error, reason} ->
        Logger.error("attachment object head failed: #{inspect(reason)}")
        {:error, {:invalid, "could not store the attachment"}}
    end
  end

  defp put_remote(key, data) do
    case ObjectStore.put(key, data, store_opts()) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error("attachment object put failed: #{inspect(reason)}")
        {:error, {:invalid, "could not store the attachment"}}
    end
  end

  defp read_through(path, key) do
    if remote?() do
      case ObjectStore.get(key, store_opts()) do
        {:ok, data} ->
          _ = write_file(path, data)
          trim_cache(path)
          {:ok, data}

        {:error, _} ->
          {:error, :missing}
      end
    else
      {:error, :missing}
    end
  end

  defp write_file(path, data) do
    tmp = path <> ".#{System.unique_integer([:positive])}.tmp"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, data),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, reason} ->
        _ = File.rm(tmp)
        Logger.error("attachment blob write failed: #{inspect(reason)}")
        {:error, {:invalid, "could not store the attachment"}}
    end
  end

  # Keep the cache under its byte cap, evicting the least recently used blob
  # (oldest mtime; reads touch it) that the store confirms it holds. `keep` is
  # the file just filled, never evicted.
  defp trim_cache(keep) do
    root = cache_root(keep)
    max = cache_max_bytes()

    files =
      for {path, key} <- local_blobs(root),
          {:ok, %File.Stat{size: size, mtime: mtime}} <- [File.stat(path, time: :posix)],
          do: %{path: path, key: key, size: size, mtime: mtime}

    total = files |> Enum.map(& &1.size) |> Enum.sum()

    if total > max do
      _ =
        files
        |> Enum.reject(&(&1.path == keep))
        |> Enum.sort_by(& &1.mtime)
        |> Enum.reduce_while(total, fn f, remaining ->
          cond do
            remaining <= max -> {:halt, remaining}
            stored?(f.key) -> evict(f, remaining)
            true -> {:cont, remaining}
          end
        end)
    end

    :ok
  end

  defp evict(f, remaining) do
    _ = File.rm(f.path)
    {:cont, remaining - f.size}
  end

  # `<root>/<ws>/<aa>/<file>` -> `<root>`.
  defp cache_root(path), do: path |> Path.dirname() |> Path.dirname() |> Path.dirname()

  defp stored?(key), do: match?({:ok, _}, ObjectStore.head(key, store_opts()))

  defp cache_max_bytes do
    case Keyword.get(app_config(), :cache_max_bytes) do
      n when is_integer(n) and n >= 0 -> n
      _ -> @default_cache_max_bytes
    end
  end

  defp store_opts do
    case Keyword.get(app_config(), :object_store) do
      %Config{} = config -> [config: config]
      _ -> []
    end
  end

  defp app_config, do: Application.get_env(:archeto, :attachments, [])
end
