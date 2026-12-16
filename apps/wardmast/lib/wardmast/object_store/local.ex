defmodule Wardmast.ObjectStore.Local do
  @moduledoc """
  `Wardmast.ObjectStore` on a directory: key `a/b` is the file `<root>/a/b`.

  Writes go to a sibling `*.part-<hex>` file and are renamed into place, so a
  reader never sees half an object and a failed `put` leaves nothing behind
  (`list/2` ignores in-flight part files). A key whose path passes through a
  symlink is refused, so a planted link cannot redirect a write out of the root.
  """

  @behaviour Wardmast.ObjectStore

  @default_chunk 8 * 1024 * 1024
  @part ~r/\.part-[0-9a-f]{16}$/

  alias Wardmast.ObjectStore.Config

  @impl true
  def put_object(%Config{local_root: root}, key, body, _opts) do
    with {:ok, path} <- resolve(root, key),
         :ok <- mkdir(Path.dirname(path)),
         tmp = path <> ".part-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower),
         :ok <- write_file(tmp, body) do
      rename(tmp, path)
    end
  end

  @impl true
  def get_object(%Config{local_root: root}, key) do
    with {:ok, path} <- resolve(root, key) do
      case File.read(path) do
        {:ok, data} -> {:ok, data}
        {:error, reason} when reason in [:enoent, :eisdir, :enotdir] -> {:error, :not_found}
        {:error, reason} -> {:error, {:io, reason}}
      end
    end
  end

  @impl true
  def head_object(%Config{local_root: root}, key) do
    with {:ok, path} <- resolve(root, key), do: stat(path, key)
  end

  @impl true
  def delete_object(%Config{local_root: root}, key) do
    with {:ok, path} <- resolve(root, key) do
      case File.rm(path) do
        :ok -> :ok
        {:error, reason} when reason in [:enoent, :enotdir] -> :ok
        {:error, reason} -> {:error, {:io, reason}}
      end
    end
  end

  @impl true
  def list_objects(%Config{local_root: root}, prefix) do
    dirs = prefix |> String.split("/") |> Enum.drop(-1)

    if any_symlink?(root, dirs) do
      {:error, :invalid_key}
    else
      base = Path.join([root | dirs])

      keys =
        base
        |> walk(root)
        |> Enum.filter(&String.starts_with?(&1, prefix))
        |> Enum.reject(&Regex.match?(@part, &1))

      entries =
        for key <- keys,
            {:ok, meta} <- [stat(Path.join(root, key), key)],
            do: meta

      {:ok, entries}
    end
  end

  @impl true
  def stream_object(%Config{local_root: root} = config, key, opts) do
    with {:ok, _meta} <- head_object(config, key),
         {:ok, path} <- resolve(root, key) do
      {:ok, File.stream!(path, Keyword.get(opts, :chunk_size, @default_chunk), [])}
    end
  end

  # ---- helpers ---------------------------------------------------------------------

  defp resolve(root, key) do
    segments = String.split(key, "/")

    if any_symlink?(root, segments) do
      {:error, :invalid_key}
    else
      {:ok, Path.join([root | segments])}
    end
  end

  # Is any cumulative path `<root>/s1`, `<root>/s1/s2`, ... a symlink?
  defp any_symlink?(root, segments) do
    segments
    |> Enum.scan(root, &Path.join(&2, &1))
    |> Enum.any?(&symlink?/1)
  end

  defp symlink?(path) do
    match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))
  end

  defp mkdir(dir) do
    case File.mkdir_p(dir) do
      :ok -> :ok
      {:error, reason} -> {:error, {:io, reason}}
    end
  end

  defp write_file(tmp, body) do
    case File.open(tmp, [:write, :raw, :binary]) do
      {:ok, io} ->
        result = write_body(io, body)
        _ = File.close(io)

        case result do
          :ok ->
            :ok

          error ->
            _ = File.rm(tmp)
            error
        end

      {:error, reason} ->
        {:error, {:io, reason}}
    end
  end

  defp write_body(io, body) when is_binary(body) or is_list(body), do: write_chunk(io, body)

  defp write_body(io, enumerable) do
    Enum.reduce_while(enumerable, :ok, fn chunk, :ok ->
      case write_chunk(io, chunk) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  rescue
    exception -> {:error, {:source, exception}}
  end

  defp write_chunk(io, chunk) do
    case :file.write(io, chunk) do
      :ok -> :ok
      {:error, reason} -> {:error, {:io, reason}}
    end
  end

  defp rename(tmp, path) do
    case File.rename(tmp, path) do
      :ok ->
        :ok

      {:error, reason} ->
        _ = File.rm(tmp)
        {:error, {:io, reason}}
    end
  end

  defp stat(path, key) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{type: :regular, size: size, mtime: mtime}} ->
        {:ok, %{key: key, size: size, last_modified: DateTime.from_unix!(mtime), etag: nil}}

      {:ok, _other} ->
        {:error, :not_found}

      {:error, reason} when reason in [:enoent, :enotdir] ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, {:io, reason}}
    end
  end

  defp walk(dir, root) do
    case File.ls(dir) do
      {:ok, names} ->
        Enum.flat_map(names, fn name ->
          path = Path.join(dir, name)

          case File.lstat(path) do
            {:ok, %File.Stat{type: :regular}} -> [Path.relative_to(path, root)]
            {:ok, %File.Stat{type: :directory}} -> walk(path, root)
            _ -> []
          end
        end)

      {:error, _} ->
        []
    end
  end
end
