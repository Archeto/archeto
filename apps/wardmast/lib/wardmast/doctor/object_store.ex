defmodule Wardmast.Doctor.ObjectStore do
  @moduledoc """
  `arb doctor`: is the configured `Wardmast.ObjectStore` usable?

  Writes a small probe object, `head`s it (the size must match what was
  written) and deletes it, so a read-only bucket, bad credentials, a wrong
  endpoint or region, a missing bucket and a network failure all fail the
  check at the step that broke. The default `Local` backend is probed the same
  way against its root directory.

  The report never carries a credential: failures name the step and the
  error class (an S3 error code, a transport reason, a POSIX code).
  """

  alias Wardmast.ObjectStore
  alias Wardmast.ObjectStore.Config

  @type report :: %{
          required(:backend) => String.t(),
          required(:status) => String.t(),
          required(:detail) => String.t(),
          optional(:bucket) => String.t(),
          optional(:endpoint) => String.t()
        }

  @doc """
  Probe the store. Options: `:config` (a `Wardmast.ObjectStore.Config`), or
  `:env` / `:req_options` as for `Wardmast.ObjectStore.Config.current/1`.
  """
  @spec report(keyword()) :: report()
  def report(opts \\ []) do
    case config(opts) do
      {:ok, config} ->
        probe(config)

      {:error, {:invalid_config, message}} ->
        %{backend: backend_hint(opts), status: "fail", detail: message}
    end
  end

  defp config(opts) do
    case Keyword.fetch(opts, :config) do
      {:ok, config} -> {:ok, config}
      :error -> Config.current(Keyword.take(opts, [:env, :req_options]))
    end
  end

  # With an invalid config there is no struct; read the backend name from the env.
  defp backend_hint(opts) do
    env = Keyword.get_lazy(opts, :env, &System.get_env/0)
    if Wardmast.Env.get_from(env, "WARDMAST_OBJECT_STORE") == "s3", do: "s3", else: "local"
  end

  defp probe(config) do
    key = ".wardmast-doctor-probe-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    body = "wardmast object store probe " <> key
    opts = [config: config, content_type: "text/plain"]

    result =
      with {:put, :ok} <- {:put, ObjectStore.put(key, body, opts)},
           {:head, {:ok, %{size: size}}} <- {:head, ObjectStore.head(key, opts)},
           {:head, :ok} <-
             {:head, if(size == byte_size(body), do: :ok, else: {:size_mismatch, size})},
           {:delete, :ok} <- {:delete, ObjectStore.delete(key, opts)} do
        :ok
      else
        {step, {:error, error}} ->
          # Do not leave the probe behind when a later step failed.
          _ = ObjectStore.delete(key, opts)
          {:error, step, error}

        {step, {:size_mismatch, _} = error} ->
          _ = ObjectStore.delete(key, opts)
          {:error, step, error}
      end

    describe(config, result)
  end

  defp describe(config, :ok) do
    base(config, "ok", "put/head/delete of a probe object succeeded on #{where(config)}")
  end

  defp describe(config, {:error, step, error}) do
    base(config, "fail", "#{step} failed on #{where(config)}: #{reason(error)}")
  end

  defp base(%Config{backend: :local}, status, detail),
    do: %{backend: "local", status: status, detail: detail}

  defp base(%Config{backend: :s3, s3: s3}, status, detail) do
    %{backend: "s3", status: status, detail: detail, bucket: s3.bucket, endpoint: s3.endpoint}
  end

  defp where(%Config{backend: :local, local_root: root}), do: "local root #{root}"
  defp where(%Config{backend: :s3, s3: s3}), do: "bucket #{s3.bucket} at #{s3.endpoint}"

  defp reason(:not_found), do: "the probe object was not found after it was written"
  defp reason({:size_mismatch, size}), do: "head reported #{size} bytes for the probe"
  defp reason({:http, status, ""}), do: "HTTP #{status}"
  defp reason({:http, status, code}), do: "HTTP #{status} #{code}"
  defp reason({:transport, reason}), do: "cannot reach the endpoint (#{inspect(reason)})"
  defp reason({:credentials, reason}), do: "no credentials (#{inspect(reason)})"
  defp reason({:io, posix}), do: "filesystem error (#{inspect(posix)})"
  defp reason(other), do: inspect(other)
end
