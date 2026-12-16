defmodule Wardmast.ObjectStore.Config do
  @moduledoc """
  Parses the object-store configuration from the environment.

  Everything is read from `WARDMAST_OBJECT_STORE_*` (legacy `ARB_*` spellings
  work through `Wardmast.Env`):

    * `WARDMAST_OBJECT_STORE` — `local` (default) or `s3`.
    * `WARDMAST_OBJECT_STORE_PREFIX` — a key prefix applied to every object
      (both backends), e.g. `install-1`; leading/trailing slashes are dropped.

  ### Local

    * `WARDMAST_OBJECT_STORE_PATH` — the root directory; default
      `<data home>/objects`.

  ### S3 (AWS, Cloudflare R2, Backblaze B2, MinIO, anything S3-compatible)

    * `WARDMAST_OBJECT_STORE_BUCKET` — required.
    * `WARDMAST_OBJECT_STORE_ENDPOINT` — `https://host[:port]`; default
      `https://s3.<region>.amazonaws.com`.
    * `WARDMAST_OBJECT_STORE_REGION` — default `AWS_REGION` /
      `AWS_DEFAULT_REGION`, then `us-east-1`.
    * `WARDMAST_OBJECT_STORE_PATH_STYLE` — `true` for `endpoint/bucket/key`
      addressing, `false` for `bucket.endpoint/key`. Default: `false` for the AWS
      endpoint, `true` once a custom endpoint is set (MinIO and most self-hosted
      stores need it).
    * Credentials: `WARDMAST_OBJECT_STORE_ACCESS_KEY_ID`,
      `WARDMAST_OBJECT_STORE_SECRET_ACCESS_KEY` and the optional
      `WARDMAST_OBJECT_STORE_SESSION_TOKEN`. Each also accepts a `_REF` pointer
      (`file:`, `aws-sm:`, `aws-ssm:`, `keychain:`; see
      `Wardmast.SecretRefs.External`) which wins over the inline value, and a
      broken pointer is an error, never a silent fall-back. Leave the key pair
      unset to use the ambient AWS credential chain
      (`Wardmast.SecretRefs.AwsCredentials`): environment, container role, shared
      file, instance role.

  Errors are `{:error, {:invalid_config, message}}`; the message names the
  variable and never a value.
  """

  alias Wardmast.SecretRefs.External

  @prefix "WARDMAST_OBJECT_STORE"
  @aws_endpoint_default_region "us-east-1"

  @enforce_keys [:backend]
  defstruct backend: :local, prefix: "", local_root: nil, s3: nil

  @type s3 :: %{
          endpoint: String.t(),
          bucket: String.t(),
          region: String.t(),
          path_style: boolean(),
          access_key_id: String.t() | nil,
          secret_access_key: String.t() | nil,
          session_token: String.t() | nil,
          req_options: keyword()
        }

  @type t :: %__MODULE__{
          backend: :local | :s3,
          prefix: String.t(),
          local_root: String.t() | nil,
          s3: s3() | nil
        }

  @type error :: {:invalid_config, String.t()}

  @doc """
  The configuration in force: the OS environment, plus the optional
  `config :wardmast, Wardmast.ObjectStore, req_options: [...]` test seam.

  Options: `:env` (an explicit env map) and `:req_options` override both.
  """
  @spec current(keyword()) :: {:ok, t()} | {:error, error()}
  def current(opts \\ []) do
    env = Keyword.get_lazy(opts, :env, &System.get_env/0)

    req_options =
      Keyword.get_lazy(opts, :req_options, fn ->
        :wardmast
        |> Application.get_env(Wardmast.ObjectStore, [])
        |> Keyword.get(:req_options, [])
      end)

    from_env(env, req_options)
  end

  @doc "Parse an env map (name => value)."
  @spec from_env(%{optional(String.t()) => String.t()}, keyword()) ::
          {:ok, t()} | {:error, error()}
  def from_env(env, req_options \\ []) when is_map(env) do
    with {:ok, backend} <- backend(env),
         {:ok, prefix} <- env |> get(@prefix <> "_PREFIX") |> normalise_prefix() do
      case backend do
        :local ->
          {:ok, %__MODULE__{backend: :local, prefix: prefix, local_root: local_root(env)}}

        :s3 ->
          with {:ok, s3} <- s3(env, req_options),
               do: {:ok, %__MODULE__{backend: :s3, prefix: prefix, s3: s3}}
      end
    end
  end

  defp backend(env) do
    case env |> get(@prefix) |> blank_to_nil() do
      nil -> {:ok, :local}
      value -> parse_backend(String.downcase(String.trim(value)), value)
    end
  end

  defp parse_backend("local", _), do: {:ok, :local}
  defp parse_backend("s3", _), do: {:ok, :s3}
  defp parse_backend(_, raw), do: invalid("#{@prefix}=#{inspect(raw)} is not one of: local, s3")

  defp local_root(env) do
    case env |> get(@prefix <> "_PATH") |> blank_to_nil() do
      nil -> Path.join(Wardmast.Env.data_home(), "objects")
      path -> Path.expand(path)
    end
  end

  defp s3(env, req_options) do
    with {:ok, bucket} <- required(env, "_BUCKET"),
         {:ok, endpoint} <- endpoint(env),
         region = region(env),
         {:ok, path_style} <- path_style(env, endpoint),
         {:ok, key_id} <- secret(env, "_ACCESS_KEY_ID"),
         {:ok, secret} <- secret(env, "_SECRET_ACCESS_KEY"),
         {:ok, token} <- secret(env, "_SESSION_TOKEN"),
         :ok <- both_or_neither(key_id, secret) do
      {:ok,
       %{
         endpoint: endpoint || "https://s3.#{region}.amazonaws.com",
         bucket: bucket,
         region: region,
         path_style: path_style,
         access_key_id: key_id,
         secret_access_key: secret,
         session_token: token,
         req_options: req_options
       }}
    end
  end

  defp required(env, suffix) do
    case env |> get(@prefix <> suffix) |> blank_to_nil() do
      nil -> invalid("#{@prefix}#{suffix} is required when #{@prefix}=s3")
      value -> {:ok, String.trim(value)}
    end
  end

  defp endpoint(env) do
    case env |> get(@prefix <> "_ENDPOINT") |> blank_to_nil() do
      nil ->
        {:ok, nil}

      raw ->
        raw = raw |> String.trim() |> String.trim_trailing("/")

        case URI.parse(raw) do
          %URI{scheme: scheme, host: host, path: path}
          when scheme in ["http", "https"] and is_binary(host) and host != "" and
                 path in [nil, ""] ->
            {:ok, raw}

          _ ->
            invalid(
              "#{@prefix}_ENDPOINT must look like https://host[:port] (no path), got #{inspect(raw)}"
            )
        end
    end
  end

  defp region(env) do
    blank_to_nil(get(env, @prefix <> "_REGION")) || blank_to_nil(Map.get(env, "AWS_REGION")) ||
      blank_to_nil(Map.get(env, "AWS_DEFAULT_REGION")) || @aws_endpoint_default_region
  end

  defp path_style(env, endpoint) do
    case env |> get(@prefix <> "_PATH_STYLE") |> blank_to_nil() do
      nil -> {:ok, not is_nil(endpoint)}
      raw -> parse_bool(String.downcase(String.trim(raw)), raw)
    end
  end

  defp parse_bool(v, _) when v in ["1", "true", "yes", "on"], do: {:ok, true}
  defp parse_bool(v, _) when v in ["0", "false", "no", "off"], do: {:ok, false}

  defp parse_bool(_, raw),
    do: invalid("#{@prefix}_PATH_STYLE must be true or false, got #{inspect(raw)}")

  # `NAME_REF` wins over `NAME`; a broken pointer is an error.
  defp secret(env, suffix) do
    name = @prefix <> suffix

    case env |> get(name <> "_REF") |> blank_to_nil() do
      nil ->
        {:ok, env |> get(name) |> blank_to_nil()}

      ref ->
        ref = String.trim(ref)

        case External.resolve(ref) do
          {:ok, value} ->
            {:ok, value}

          {:error, reason} ->
            invalid(
              "#{name}_REF=#{ref} could not be resolved: #{External.describe_error(reason)}"
            )
        end
    end
  end

  defp both_or_neither(nil, nil), do: :ok
  defp both_or_neither(id, secret) when is_binary(id) and is_binary(secret), do: :ok

  defp both_or_neither(_, _),
    do:
      invalid(
        "#{@prefix}_ACCESS_KEY_ID and #{@prefix}_SECRET_ACCESS_KEY must be set together (or both left to the AWS credential chain)"
      )

  defp normalise_prefix(nil), do: {:ok, ""}

  defp normalise_prefix(raw) do
    segments = String.split(raw, "/", trim: true)

    if Enum.any?(segments, &(&1 in [".", ".."])) do
      invalid("#{@prefix}_PREFIX must not contain \".\" or \"..\" segments, got #{inspect(raw)}")
    else
      {:ok, Enum.join(segments, "/")}
    end
  end

  defp get(env, name), do: Wardmast.Env.get_from(env, name)

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(v), do: if(String.trim(v) == "", do: nil, else: v)

  defp invalid(message), do: {:error, {:invalid_config, message}}
end
