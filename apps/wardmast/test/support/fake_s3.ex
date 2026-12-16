defmodule Wardmast.Test.FakeS3 do
  @moduledoc """
  An in-process S3 fixture for `Wardmast.ObjectStore.S3` tests (handed to Req as
  its `plug:`), standing in for MinIO. It is not a mock of the client: it
  **independently recomputes the SigV4 signature** of every request (own
  canonical-request and key-derivation code, none of Req's) and answers `403
  SignatureDoesNotMatch` on a mismatch, so a request the client signs wrongly
  fails here the way it would against a real service.

  Supports PutObject, GetObject (with `Range`), HeadObject, DeleteObject and
  ListObjectsV2 (2 keys per page, to exercise pagination), path-style and
  virtual-hosted addressing. `start/1` returns `{plug, pid}`; `objects/1` reads
  the stored map and `requests/1` the request log.
  """

  import Plug.Conn

  @page 2

  @doc "Start the fixture state. Options: `:access_key_id`, `:secret_access_key`, `:region`, `:bucket`."
  def start(opts) do
    {:ok, pid} =
      Agent.start_link(fn -> %{objects: %{}, requests: [], fail: nil, opts: Map.new(opts)} end)

    {fn conn -> handle(conn, pid) end, pid}
  end

  def objects(pid), do: Agent.get(pid, & &1.objects)
  def requests(pid), do: Agent.get(pid, &Enum.reverse(&1.requests))

  @doc "Make every following request answer `{status, code}` (nil to stop)."
  def fail_with(pid, failure), do: Agent.update(pid, &%{&1 | fail: failure})

  defp handle(conn, pid) do
    {:ok, body, conn} = read_body(conn, length: 100_000_000)
    state = Agent.get(pid, & &1)
    Agent.update(pid, &%{&1 | requests: [request_summary(conn, body) | &1.requests]})

    cond do
      state.fail ->
        {status, code} = state.fail
        error(conn, status, code)

      not valid_signature?(conn, body, state.opts) ->
        error(conn, 403, "SignatureDoesNotMatch")

      true ->
        {bucket, key} = bucket_and_key(conn, state.opts)
        dispatch(conn, pid, state, bucket, key, body)
    end
  end

  defp request_summary(conn, body) do
    %{
      method: conn.method,
      host: conn.host,
      path: conn.request_path,
      query: conn.query_string,
      headers: Map.new(conn.req_headers),
      body_size: byte_size(body)
    }
  end

  # ---- routing -----------------------------------------------------------------------

  defp bucket_and_key(conn, opts) do
    bucket = opts.bucket
    path = URI.decode(conn.request_path)

    cond do
      String.starts_with?(conn.host, bucket <> ".") ->
        {bucket, String.trim_leading(path, "/")}

      String.starts_with?(path, "/" <> bucket) ->
        {bucket, path |> String.replace_prefix("/" <> bucket, "") |> String.trim_leading("/")}

      true ->
        {nil, nil}
    end
  end

  defp dispatch(conn, _pid, _state, nil, _key, _body), do: error(conn, 404, "NoSuchBucket")

  defp dispatch(%{method: "PUT"} = conn, pid, _state, _bucket, key, body) do
    Agent.update(pid, &%{&1 | objects: Map.put(&1.objects, key, {body, DateTime.utc_now()})})
    conn |> put_resp_header("etag", "\"" <> md5(body) <> "\"") |> send_resp(200, "")
  end

  defp dispatch(%{method: "GET"} = conn, _pid, state, _bucket, "", _body), do: list(conn, state)

  defp dispatch(%{method: m} = conn, _pid, state, _bucket, key, _body)
       when m in ["GET", "HEAD"] do
    case Map.fetch(state.objects, key) do
      {:ok, {data, modified}} -> send_object(conn, data, modified)
      :error when m == "HEAD" -> send_resp(conn, 404, "")
      :error -> error(conn, 404, "NoSuchKey")
    end
  end

  defp dispatch(%{method: "DELETE"} = conn, pid, _state, _bucket, key, _body) do
    Agent.update(pid, &%{&1 | objects: Map.delete(&1.objects, key)})
    send_resp(conn, 204, "")
  end

  defp send_object(conn, data, modified) do
    conn =
      conn
      |> put_resp_header("etag", "\"" <> md5(data) <> "\"")
      |> put_resp_header("last-modified", http_date(modified))

    case get_req_header(conn, "range") do
      ["bytes=" <> range] when conn.method == "GET" ->
        [from, to] = range |> String.split("-") |> Enum.map(&String.to_integer/1)
        slice = binary_part(data, from, min(to, byte_size(data) - 1) - from + 1)
        send_resp(conn, 206, slice)

      _ when conn.method == "HEAD" ->
        conn
        |> put_resp_header("content-length", Integer.to_string(byte_size(data)))
        |> send_resp(200, "")

      _ ->
        send_resp(conn, 200, data)
    end
  end

  defp list(conn, state) do
    params = URI.decode_query(conn.query_string)
    prefix = Map.get(params, "prefix", "")
    after_key = params["continuation-token"]

    keys =
      state.objects
      |> Map.keys()
      |> Enum.filter(&String.starts_with?(&1, prefix))
      |> Enum.sort()
      |> Enum.filter(&(is_nil(after_key) or &1 > after_key))

    {page, rest} = Enum.split(keys, @page)

    contents =
      for key <- page do
        {data, modified} = Map.fetch!(state.objects, key)

        "<Contents><Key>#{encode_key(key, params)}</Key><LastModified>#{DateTime.to_iso8601(modified)}</LastModified>" <>
          "<ETag>&quot;#{md5(data)}&quot;</ETag><Size>#{byte_size(data)}</Size></Contents>"
      end

    truncated = if rest == [], do: "false", else: "true"

    token =
      if rest == [],
        do: "",
        else: "<NextContinuationToken>#{List.last(page)}</NextContinuationToken>"

    encoding =
      if params["encoding-type"] == "url", do: "<EncodingType>url</EncodingType>", else: ""

    xml =
      ~s(<?xml version="1.0" encoding="UTF-8"?><ListBucketResult>#{encoding}) <>
        "<IsTruncated>#{truncated}</IsTruncated>#{token}#{Enum.join(contents)}</ListBucketResult>"

    conn |> put_resp_content_type("application/xml") |> send_resp(200, xml)
  end

  defp encode_key(key, %{"encoding-type" => "url"}), do: URI.encode_www_form(key)
  defp encode_key(key, _), do: key |> String.replace("&", "&amp;")

  defp error(conn, status, code) do
    conn
    |> put_resp_content_type("application/xml")
    |> send_resp(
      status,
      ~s(<?xml version="1.0"?><Error><Code>#{code}</Code><Message>nope</Message></Error>)
    )
  end

  defp md5(data), do: :md5 |> :crypto.hash(data) |> Base.encode16(case: :lower)

  defp http_date(%DateTime{} = dt), do: Calendar.strftime(dt, "%a, %d %b %Y %H:%M:%S GMT")

  # ---- independent SigV4 verification -------------------------------------------------

  defp valid_signature?(conn, body, opts) do
    with [auth] <- get_req_header(conn, "authorization"),
         %{"key" => key, "date" => date, "region" => region, "signed" => signed, "sig" => sig} <-
           Regex.named_captures(
             ~r|^AWS4-HMAC-SHA256 Credential=(?<key>[^/]+)/(?<date>\d{8})/(?<region>[^/]+)/s3/aws4_request,\s*SignedHeaders=(?<signed>[^,]+),\s*Signature=(?<sig>[0-9a-f]{64})$|,
             auth
           ),
         true <- key == opts.access_key_id and region == opts.region,
         [amz_date] <- get_req_header(conn, "x-amz-date"),
         [payload_hash] <- get_req_header(conn, "x-amz-content-sha256"),
         true <- payload_hash == "UNSIGNED-PAYLOAD" or payload_hash == sha256_hex(body) do
      headers =
        for name <- String.split(signed, ";") do
          value = header_value(conn, name)
          name <> ":" <> String.trim(value) <> "\n"
        end

      canonical =
        Enum.join(
          [
            conn.method,
            canonical_path(conn.request_path),
            canonical_query(conn.query_string),
            Enum.join(headers),
            signed,
            payload_hash
          ],
          "\n"
        )

      scope = "#{date}/#{region}/s3/aws4_request"
      to_sign = Enum.join(["AWS4-HMAC-SHA256", amz_date, scope, sha256_hex(canonical)], "\n")

      signing_key =
        ["AWS4" <> opts.secret_access_key, date, region, "s3", "aws4_request"]
        |> Enum.reduce(fn data, acc -> :crypto.mac(:hmac, :sha256, acc, data) end)

      expected =
        :hmac |> :crypto.mac(:sha256, signing_key, to_sign) |> Base.encode16(case: :lower)

      expected == sig and "host" in String.split(signed, ";")
    else
      _ -> false
    end
  end

  # On the wire a real server sees `Host: host:port`; Req's in-process plug
  # adapter hands over the bare host, so rebuild it from the connection.
  defp header_value(conn, "host") do
    [value] = get_req_header(conn, "host")

    if String.contains?(value, ":") or conn.port in [80, 443],
      do: value,
      else: "#{value}:#{conn.port}"
  end

  defp header_value(conn, name) do
    [value] = get_req_header(conn, name)
    value
  end

  # S3 signs the path exactly as sent (single encoding): decode then re-encode.
  defp canonical_path(path) do
    path |> URI.decode() |> URI.encode(fn c -> c == ?/ or URI.char_unreserved?(c) end)
  end

  defp canonical_query(""), do: ""

  defp canonical_query(query) do
    query
    |> String.split("&", trim: true)
    |> Enum.map(fn pair ->
      case String.split(pair, "=", parts: 2) do
        [k, v] -> {k, v}
        [k] -> {k, ""}
      end
    end)
    |> Enum.sort()
    |> Enum.map_join("&", fn {k, v} -> k <> "=" <> v end)
  end

  defp sha256_hex(data), do: :sha256 |> :crypto.hash(data) |> Base.encode16(case: :lower)
end
