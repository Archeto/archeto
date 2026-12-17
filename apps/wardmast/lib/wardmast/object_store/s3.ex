defmodule Wardmast.ObjectStore.S3 do
  @moduledoc """
  `Wardmast.ObjectStore` on any S3-compatible endpoint (AWS S3, Cloudflare R2,
  Backblaze B2, MinIO), over `Req`'s built-in `aws_sigv4` step.

  Supported operations: `PutObject`, `GetObject` (also ranged, for streaming),
  `HeadObject`, `DeleteObject` and `ListObjectsV2` (paginated). Addressing is
  path-style (`endpoint/bucket/key`) or virtual-hosted (`bucket.endpoint/key`),
  per `Wardmast.ObjectStore.Config`. Credentials come from the config, else the
  ambient AWS chain (`Wardmast.SecretRefs.AwsCredentials`).

  Responses are mapped to the error terms documented on `Wardmast.ObjectStore`;
  an error response's body is parsed only for its S3 `<Code>` and never
  returned. Requests are not retried and time out after 30 s of silence.
  """

  @behaviour Wardmast.ObjectStore

  alias Wardmast.ObjectStore.Config
  alias Wardmast.SecretRefs.AwsCredentials

  @default_chunk 8 * 1024 * 1024
  @receive_timeout 30_000

  @impl true
  def put_object(%Config{s3: s3}, key, body, opts) do
    content_type = Keyword.get(opts, :content_type, "application/octet-stream")

    with {:ok, body, length} <- normalise_body(body, opts[:content_length]),
         {:ok, resp} <-
           request(s3, :put, key, [],
             body: body,
             headers: [
               {"content-type", content_type},
               {"content-length", Integer.to_string(length)}
             ]
           ) do
      ok_or_error(resp, :put)
    end
  end

  @impl true
  def get_object(%Config{s3: s3}, key) do
    with {:ok, resp} <- request(s3, :get, key, []) do
      case resp do
        %{status: 200, body: body} -> {:ok, body}
        resp -> {:error, failure(resp)}
      end
    end
  end

  @impl true
  def head_object(%Config{s3: s3}, key) do
    with {:ok, resp} <- request(s3, :head, key, []) do
      case resp do
        %{status: 200} ->
          {:ok,
           %{
             key: key,
             size: header(resp, "content-length") |> to_int(),
             last_modified: header(resp, "last-modified") |> parse_http_date(),
             etag: header(resp, "etag") |> unquote_etag()
           }}

        resp ->
          {:error, failure(resp)}
      end
    end
  end

  @impl true
  def delete_object(%Config{s3: s3}, key) do
    with {:ok, resp} <- request(s3, :delete, key, []) do
      case resp do
        %{status: status} when status in [200, 204, 404] -> :ok
        resp -> {:error, failure(resp)}
      end
    end
  end

  @impl true
  def list_objects(%Config{s3: s3}, prefix), do: list_page(s3, prefix, nil, [])

  @impl true
  def stream_object(%Config{s3: s3} = config, key, opts) do
    chunk = Keyword.get(opts, :chunk_size, @default_chunk)

    with {:ok, %{size: size}} <- head_object(config, key) do
      {:ok,
       Stream.resource(
         fn -> 0 end,
         fn
           :done -> {:halt, :done}
           offset when offset >= size -> {:halt, offset}
           offset -> next_chunk(s3, key, offset, min(offset + chunk, size) - 1)
         end,
         fn _ -> :ok end
       )}
    end
  end

  # ---- streaming reads ---------------------------------------------------------------

  defp next_chunk(s3, key, from, to) do
    headers = [{"range", "bytes=#{from}-#{to}"}]

    case request(s3, :get, key, [], headers: headers) do
      {:ok, %{status: 206, body: body}} ->
        {[body], to + 1}

      # A server that ignores `Range` sends the whole object: emit it and stop.
      {:ok, %{status: 200, body: body}} when from == 0 ->
        {[body], :done}

      {:ok, resp} ->
        raise "object store stream of #{key} failed: #{inspect(failure(resp))}"

      {:error, reason} ->
        raise "object store stream of #{key} failed: #{inspect(reason)}"
    end
  end

  # ---- listing -----------------------------------------------------------------------

  defp list_page(s3, prefix, token, acc) do
    query =
      [{"list-type", "2"}, {"encoding-type", "url"}, {"prefix", prefix}] ++
        if(token, do: [{"continuation-token", token}], else: [])

    with {:ok, resp} <- request(s3, :get, nil, query) do
      case resp do
        %{status: 200, body: xml} when is_binary(xml) ->
          acc = acc ++ parse_contents(xml)

          case next_token(xml) do
            nil -> {:ok, acc}
            next when next != token -> list_page(s3, prefix, next, acc)
            _same -> {:error, {:invalid_response, :continuation_token_loop}}
          end

        resp ->
          {:error, failure(resp)}
      end
    end
  end

  defp parse_contents(xml) do
    decode? = xml =~ "<EncodingType>url</EncodingType>"

    for [_, block] <- Regex.scan(~r{<Contents>(.*?)</Contents>}s, xml),
        key = tag(block, "Key"),
        is_binary(key) do
      key = if decode?, do: URI.decode_www_form(key), else: key

      %{
        key: key,
        size: block |> tag("Size") |> to_int(),
        last_modified: block |> tag("LastModified") |> parse_iso(),
        etag: block |> tag("ETag") |> unquote_etag()
      }
    end
  end

  defp next_token(xml) do
    if tag(xml, "IsTruncated") == "true", do: tag(xml, "NextContinuationToken")
  end

  defp tag(xml, name) do
    case Regex.run(~r{<#{name}>(.*?)</#{name}>}s, xml) do
      [_, value] -> unescape(value)
      _ -> nil
    end
  end

  defp unescape(value) do
    value
    |> String.replace(~r/&#x([0-9a-fA-F]+);/, fn m -> codepoint(m, 16) end)
    |> String.replace(~r/&#(\d+);/, fn m -> codepoint(m, 10) end)
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&quot;", "\"")
    |> String.replace("&apos;", "'")
    |> String.replace("&amp;", "&")
  end

  defp codepoint(match, base) do
    digits = Regex.replace(~r/[^0-9a-fA-F]/, String.replace(match, ~r/^&#x?/, ""), "")

    case Integer.parse(digits, base) do
      {cp, _} when cp in 0..0x10FFFF -> <<cp::utf8>>
      _ -> match
    end
  rescue
    ArgumentError -> match
  end

  # ---- requests ----------------------------------------------------------------------

  defp request(s3, method, key, query, extra \\ []) do
    with {:ok, sigv4} <- sigv4(s3) do
      ensure_http_started()

      req =
        [
          method: method,
          url: url(s3, key, query),
          retry: false,
          redirect: false,
          decode_body: false,
          receive_timeout: @receive_timeout,
          aws_sigv4: sigv4
        ]
        |> Keyword.merge(extra)
        |> Keyword.merge(s3.req_options)

      case Req.request(req) do
        {:ok, resp} -> {:ok, resp}
        {:error, exception} -> {:error, {:transport, transport_reason(exception)}}
      end
    end
  rescue
    exception -> {:error, {:transport, exception.__struct__}}
  end

  defp sigv4(s3) do
    case credentials(s3) do
      {:ok, creds} ->
        {:ok,
         Enum.reject(
           [
             access_key_id: creds.access_key_id,
             secret_access_key: creds.secret_access_key,
             token: creds.token,
             service: "s3",
             region: s3.region
           ],
           fn {_k, v} -> is_nil(v) end
         )}

      {:error, reason} ->
        {:error, {:credentials, reason}}
    end
  end

  defp credentials(%{access_key_id: id, secret_access_key: secret, session_token: token})
       when is_binary(id) and is_binary(secret) do
    {:ok, %{access_key_id: id, secret_access_key: secret, token: token}}
  end

  defp credentials(s3), do: AwsCredentials.fetch(s3.req_options)

  @doc false
  # Public for the signed-request tests; not part of the behaviour.
  @spec url(map(), String.t() | nil, [{String.t(), String.t()}]) :: String.t()
  def url(s3, key, query) do
    uri = URI.parse(s3.endpoint)
    object = if key, do: "/" <> encode_key(key), else: "/"

    {host, path} =
      if s3.path_style do
        {uri.host, "/" <> s3.bucket <> object}
      else
        {s3.bucket <> "." <> uri.host, object}
      end

    # A bucket-level path-style request is `/bucket/`, not `/bucket`.
    path = if s3.path_style and is_nil(key), do: "/" <> s3.bucket <> "/", else: path

    %URI{uri | host: host, path: path, query: canonical_query(query)} |> URI.to_string()
  end

  defp encode_key(key) do
    key
    |> String.split("/")
    |> Enum.map_join("/", &URI.encode(&1, fn c -> URI.char_unreserved?(c) end))
  end

  defp canonical_query([]), do: nil

  defp canonical_query(query) do
    query
    |> Enum.sort()
    |> Enum.map_join("&", fn {k, v} -> encode_component(k) <> "=" <> encode_component(v) end)
  end

  defp encode_component(value), do: URI.encode(value, &URI.char_unreserved?/1)

  defp ensure_http_started do
    _ = Application.ensure_all_started(:req)
    :ok
  end

  defp normalise_body(body, _length) when is_binary(body), do: {:ok, body, byte_size(body)}

  defp normalise_body(body, _length) when is_list(body) do
    bin = IO.iodata_to_binary(body)
    {:ok, bin, byte_size(bin)}
  end

  defp normalise_body(stream, length) when is_integer(length) and length >= 0,
    do: {:ok, stream, length}

  defp normalise_body(_stream, _), do: {:error, :content_length_required}

  # ---- responses ---------------------------------------------------------------------

  defp ok_or_error(%{status: status}, _op) when status in 200..299, do: :ok
  defp ok_or_error(resp, _op), do: {:error, failure(resp)}

  defp failure(%{status: 404, body: body}) do
    case error_code(body) do
      code when code in [nil, "", "NoSuchKey"] -> :not_found
      code -> {:http, 404, code}
    end
  end

  defp failure(%{status: status, body: body}), do: {:http, status, error_code(body) || ""}

  defp error_code(body) when is_binary(body), do: tag(body, "Code")
  defp error_code(_), do: nil

  defp transport_reason(%{reason: reason}), do: reason
  defp transport_reason(exception), do: exception.__struct__

  defp header(%{headers: headers}, name) do
    case headers do
      %{^name => [value | _]} -> value
      _ -> nil
    end
  end

  defp to_int(nil), do: 0

  defp to_int(value) do
    case Integer.parse(value) do
      {n, _} -> n
      :error -> 0
    end
  end

  defp unquote_etag(nil), do: nil
  defp unquote_etag(etag), do: String.trim(etag, "\"")

  defp parse_iso(nil), do: nil

  defp parse_iso(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp parse_http_date(nil), do: nil

  defp parse_http_date(value) do
    case :httpd_util.convert_request_date(String.to_charlist(value)) do
      {{_, _, _}, {_, _, _}} = erl ->
        case NaiveDateTime.from_erl(erl) do
          {:ok, naive} -> DateTime.from_naive!(naive, "Etc/UTC")
          _ -> nil
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  end
end
