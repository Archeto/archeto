defmodule Wardmast.ObjectStore do
  @moduledoc """
  A small key/value blob store with two backends, so ticket attachments, run
  logs and home-clone bundles can outlive a node (K8S-8, design bd-1ox9yn §4).

    * `Wardmast.ObjectStore.Local` — files under a root directory; the default,
      and what dev and test use.
    * `Wardmast.ObjectStore.S3` — any S3-compatible endpoint (AWS, Cloudflare R2,
      Backblaze B2, MinIO) over `Req` with SigV4. No new dependency.

  Backend and settings come from the environment
  (`Wardmast.ObjectStore.Config`); with nothing set, the store is `Local`.

  ## API

      ObjectStore.put("attachments/42/a.png", binary_or_iodata_or_stream)
      ObjectStore.get("attachments/42/a.png")      #=> {:ok, binary}
      ObjectStore.head("attachments/42/a.png")     #=> {:ok, %{key:, size:, last_modified:, etag:}}
      ObjectStore.stream("runs/x/log")             #=> {:ok, Enumerable.t()} (chunked)
      ObjectStore.list("attachments/42/")          #=> {:ok, [%{key:, size:, ...}]}
      ObjectStore.delete("attachments/42/a.png")   #=> :ok (also when absent)

  Every function takes `config: %Config{}` in its options to bypass the
  environment. Keys are `/`-separated relative paths without empty, `.` or `..`
  segments; anything else is `{:error, :invalid_key}`. The configured prefix is
  applied and stripped here, so callers never see it.

  ## Error semantics

    * `{:error, :not_found}` — `get`, `head` and `stream` of an absent key.
      `delete` of an absent key is `:ok`.
    * `{:error, :invalid_key}` / `{:error, {:invalid_config, message}}`.
    * `{:error, {:http, status, code}}` — the S3 service refused (`code` is the
      S3 error code such as `"AccessDenied"`, or `""`); the response body is
      never carried.
    * `{:error, {:transport, reason}}` — the S3 endpoint could not be reached.
    * `{:error, {:credentials, reason}}` — no S3 credentials could be found.
    * `{:error, {:io, posix}}` — a Local filesystem failure.
    * `{:error, {:source, exception}}` — the stream passed to `put` raised;
      nothing is stored.
    * `{:error, :content_length_required}` — S3 `put` of a stream without
      `content_length:`.

  Nothing is retried here; callers own their retry policy.

  ## Streaming

  `put/3` accepts a binary, iodata or any `Enumerable` of iodata chunks. S3 needs
  the total size for a stream (`content_length: n`), sent as one `PUT` (the S3
  single-object limit of 5 GiB applies). `stream/2` reads in `:chunk_size` pieces
  (default 8 MiB), by ranged `GET`s on S3, so a large object is never held whole
  in memory. A failure part-way through enumeration raises.

  ## Deployment: do not put the store on node-pinned storage

  The point of the store under Kubernetes is that data survives losing a node.
  An S3 endpoint backed by a `local-path` (or any node-local) volume, such as a
  single-replica MinIO on `local-path`, keeps the data pinned to one node and
  defeats that. Use a managed bucket (AWS S3, R2, B2) or an in-cluster store on
  replicated or network-attached storage. The same goes for the `Local` backend:
  it is correct for a single host and for dev/test, but its root is only as
  durable and as shared as the volume under it.
  """

  alias Wardmast.ObjectStore.{Config, Local, S3}

  @type key :: String.t()
  @type body :: iodata() | Enumerable.t()
  @type meta :: %{
          key: key(),
          size: non_neg_integer(),
          last_modified: DateTime.t() | nil,
          etag: String.t() | nil
        }
  @type error :: :not_found | :invalid_key | {:invalid_config, String.t()} | term()

  @callback put_object(Config.t(), key(), body(), keyword()) :: :ok | {:error, error()}
  @callback get_object(Config.t(), key()) :: {:ok, binary()} | {:error, error()}
  @callback head_object(Config.t(), key()) :: {:ok, meta()} | {:error, error()}
  @callback delete_object(Config.t(), key()) :: :ok | {:error, error()}
  @callback list_objects(Config.t(), String.t()) :: {:ok, [meta()]} | {:error, error()}
  @callback stream_object(Config.t(), key(), keyword()) ::
              {:ok, Enumerable.t()} | {:error, error()}

  @doc "Store `body` under `key`, replacing any existing object."
  @spec put(key(), body(), keyword()) :: :ok | {:error, error()}
  def put(key, body, opts \\ []) do
    with_object(key, opts, fn backend, config, full ->
      backend.put_object(config, full, body, opts)
    end)
  end

  @doc "The whole object as a binary."
  @spec get(key(), keyword()) :: {:ok, binary()} | {:error, error()}
  def get(key, opts \\ []) do
    with_object(key, opts, fn backend, config, full -> backend.get_object(config, full) end)
  end

  @doc "Size and timestamps of an object, without its body."
  @spec head(key(), keyword()) :: {:ok, meta()} | {:error, error()}
  def head(key, opts \\ []) do
    with_object(key, opts, fn backend, config, full ->
      with {:ok, meta} <- backend.head_object(config, full), do: {:ok, unscope(meta, config)}
    end)
  end

  @doc "Remove an object; removing an absent one succeeds."
  @spec delete(key(), keyword()) :: :ok | {:error, error()}
  def delete(key, opts \\ []) do
    with_object(key, opts, fn backend, config, full -> backend.delete_object(config, full) end)
  end

  @doc """
  The object as a lazy stream of binaries (`:chunk_size`, default 8 MiB). The
  object's existence is checked up front; a failure while enumerating raises.
  """
  @spec stream(key(), keyword()) :: {:ok, Enumerable.t()} | {:error, error()}
  def stream(key, opts \\ []) do
    with_object(key, opts, fn backend, config, full ->
      backend.stream_object(config, full, opts)
    end)
  end

  @doc """
  Objects whose key starts with `prefix` (a plain string prefix, not a
  directory), sorted by key. `""` lists everything under the configured prefix.
  """
  @spec list(String.t(), keyword()) :: {:ok, [meta()]} | {:error, error()}
  def list(prefix \\ "", opts \\ []) do
    with {:ok, config} <- config(opts),
         :ok <- validate_prefix(prefix),
         {:ok, entries} <- backend(config).list_objects(config, scope_prefix(config, prefix)) do
      {:ok, entries |> Enum.map(&unscope(&1, config)) |> Enum.sort_by(& &1.key)}
    end
  end

  @doc "The configuration in force (`opts[:config]` or the environment)."
  @spec config(keyword()) :: {:ok, Config.t()} | {:error, error()}
  def config(opts \\ []) do
    case Keyword.fetch(opts, :config) do
      {:ok, %Config{} = config} -> {:ok, config}
      :error -> Config.current()
    end
  end

  @doc "The backend module for a config."
  @spec backend(Config.t()) :: module()
  def backend(%Config{backend: :local}), do: Local
  def backend(%Config{backend: :s3}), do: S3

  @doc "True when `key` is a safe relative object key."
  @spec valid_key?(term()) :: boolean()
  def valid_key?(key) when is_binary(key) and key != "" do
    String.valid?(key) and not String.contains?(key, <<0>>) and
      key |> String.split("/") |> Enum.all?(&(&1 not in ["", ".", ".."]))
  end

  def valid_key?(_), do: false

  defp with_object(key, opts, fun) do
    with true <- valid_key?(key) || {:error, :invalid_key},
         {:ok, config} <- config(opts) do
      fun.(backend(config), config, scope_key(config, key))
    end
  end

  defp validate_prefix(""), do: :ok

  defp validate_prefix(prefix) when is_binary(prefix) do
    if valid_key?(String.trim_trailing(prefix, "/")), do: :ok, else: {:error, :invalid_key}
  end

  defp validate_prefix(_), do: {:error, :invalid_key}

  defp scope_key(%Config{prefix: ""}, key), do: key
  defp scope_key(%Config{prefix: p}, key), do: p <> "/" <> key

  defp scope_prefix(%Config{prefix: ""}, prefix), do: prefix
  defp scope_prefix(%Config{prefix: p}, prefix), do: p <> "/" <> prefix

  defp unscope(meta, %Config{prefix: ""}), do: meta

  defp unscope(%{key: key} = meta, %Config{prefix: p}) do
    %{meta | key: String.replace_prefix(key, p <> "/", "")}
  end
end
