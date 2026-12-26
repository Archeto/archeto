defmodule Archeto.Test.AgyVertexStub do
  @moduledoc """
  A loopback stand-in for what the `agy` CLI calls when it signs in with a
  service-account key: the OAuth token exchange and Vertex AI's
  `streamGenerateContent`. It lets a test run the real, pinned `agy` — its own
  permission engine and file tools — with no Google account and no model: the
  stub plays the model, asking for one tool call and recording what agy sends
  back.

  `agy` has no usable base-URL override, so the stub is its `HTTPS_PROXY`: it
  answers the `CONNECT` for the Vertex host and terminates TLS itself with a
  throwaway CA that agy trusts through `SSL_CERT_FILE`. Every other `CONNECT` is
  refused.

  Use `env/1` for agy's environment, and a key whose `token_uri` is
  `token_uri/1` (`Archeto.Accounts.ServiceAccountKey`).
  """

  @vertex_host "aiplatform.googleapis.com"
  @timeout 30_000

  @doc """
  Start the stub under the calling test, writing its CA to `dir`. `call` is the
  one tool call the "model" asks for, `%{name: tool, args: map}`.
  """
  def start!(dir, call) do
    {server_opts, ca_file} = certificates(dir)

    requests =
      ExUnit.Callbacks.start_supervised!(%{
        id: make_ref(),
        start: {Agent, :start_link, [fn -> [] end]}
      })

    tasks = ExUnit.Callbacks.start_supervised!({Task.Supervisor, []}, id: make_ref())

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, packet: :http_bin])

    {:ok, port} = :inet.port(listener)
    state = %{call: call, requests: requests, tls: server_opts, tasks: tasks}
    {:ok, _} = Task.Supervisor.start_child(tasks, fn -> accept(listener, state) end)

    %{port: port, requests: requests, ca_file: ca_file}
  end

  @doc """
  The environment that points agy at the stub.

  It also turns off agy's auto-updater, a detached `agy --bg-updater` process
  that outlives the run and writes under its `$HOME` (bd-dexrkk).
  """
  def env(%{port: port, ca_file: ca_file}) do
    url = "http://127.0.0.1:#{port}"

    [
      {"HTTPS_PROXY", url},
      {"HTTP_PROXY", url},
      {"NO_PROXY", "127.0.0.1"},
      {"SSL_CERT_FILE", ca_file},
      {"AGY_CLI_DISABLE_AUTO_UPDATE", "true"}
    ]
  end

  @doc "The `token_uri` to put in the service-account key."
  def token_uri(%{port: port}), do: "http://127.0.0.1:#{port}/token"

  @doc "The decoded `generateContent` request bodies, oldest first."
  def requests(%{requests: agent}), do: agent |> Agent.get(& &1) |> Enum.reverse()

  defp accept(listener, state) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        {:ok, pid} =
          Task.Supervisor.start_child(state.tasks, fn ->
            receive do
              :go -> serve(socket, state)
            end
          end)

        :ok = :gen_tcp.controlling_process(socket, pid)
        send(pid, :go)
        accept(listener, state)

      {:error, :closed} ->
        :ok
    end
  end

  defp serve(socket, state) do
    case read_head(:gen_tcp, socket) do
      {:ok, "CONNECT", {:scheme, @vertex_host, "443"}, _headers} ->
        :ok = :gen_tcp.send(socket, "HTTP/1.1 200 Connection established\r\n\r\n")
        :ok = :inet.setopts(socket, packet: :raw)
        {:ok, tls} = :ssl.handshake(socket, state.tls, @timeout)
        :ok = :ssl.setopts(tls, packet: :http_bin)

        with {:ok, method, target, headers} <- read_head(:ssl, tls) do
          respond(:ssl, tls, method, target, headers, state)
        end

        :ssl.close(tls)

      {:ok, "CONNECT", _other, _headers} ->
        reply(:gen_tcp, socket, "403 Forbidden", "text/plain", "")

      {:ok, method, target, headers} ->
        respond(:gen_tcp, socket, method, target, headers, state)

      _closed ->
        :ok
    end
  end

  defp respond(transport, socket, method, {:abs_path, path}, headers, state) do
    body = read_body(transport, socket, method, headers)

    cond do
      path == "/token" ->
        token = %{access_token: "stub", token_type: "Bearer", expires_in: 3600}
        reply(transport, socket, "200 OK", "application/json", Jason.encode!(token))

      String.contains?(path, "GenerateContent") ->
        request = Jason.decode!(gunzip(headers, body))
        Agent.update(state.requests, &[request | &1])
        chunk = chunk(model_part(request, state.call))

        reply(
          transport,
          socket,
          "200 OK",
          "text/event-stream",
          "data: #{Jason.encode!(chunk)}\r\n\r\n"
        )

      true ->
        reply(transport, socket, "404 Not Found", "text/plain", "")
    end
  end

  defp respond(transport, socket, _method, _target, _headers, _state),
    do: reply(transport, socket, "404 Not Found", "text/plain", "")

  defp read_head(transport, socket) do
    case transport.recv(socket, 0, @timeout) do
      {:ok, {:http_request, method, target, _version}} ->
        read_headers(transport, socket, to_string(method), target, %{})

      other ->
        other
    end
  end

  defp read_headers(transport, socket, method, target, headers) do
    case transport.recv(socket, 0, @timeout) do
      {:ok, {:http_header, _, name, _, value}} ->
        headers = Map.put(headers, name |> to_string() |> String.downcase(), value)
        read_headers(transport, socket, method, target, headers)

      {:ok, :http_eoh} ->
        {:ok, method, target, headers}

      other ->
        other
    end
  end

  defp read_body(transport, socket, _method, headers) do
    set_packet(transport, socket, :raw)

    case headers do
      %{"content-length" => "0"} -> ""
      %{"content-length" => length} -> recv!(transport, socket, String.to_integer(length))
      %{"transfer-encoding" => "chunked"} -> read_chunks(transport, socket, [])
      _ -> ""
    end
  end

  defp read_chunks(transport, socket, acc) do
    set_packet(transport, socket, :line)
    {size, _} = Integer.parse(recv!(transport, socket, 0), 16)
    set_packet(transport, socket, :raw)

    case size do
      0 ->
        IO.iodata_to_binary(Enum.reverse(acc))

      size ->
        data = recv!(transport, socket, size)
        "\r\n" = recv!(transport, socket, 2)
        read_chunks(transport, socket, [data | acc])
    end
  end

  defp recv!(transport, socket, length) do
    {:ok, data} = transport.recv(socket, length, @timeout)
    data
  end

  defp set_packet(:gen_tcp, socket, packet), do: :ok = :inet.setopts(socket, packet: packet)
  defp set_packet(:ssl, socket, packet), do: :ok = :ssl.setopts(socket, packet: packet)

  defp reply(transport, socket, status, content_type, body) do
    transport.send(socket, [
      "HTTP/1.1 #{status}\r\n",
      "content-type: #{content_type}\r\n",
      "content-length: #{byte_size(body)}\r\n",
      "connection: close\r\n\r\n",
      body
    ])
  end

  # One tool call, then stop once agy has sent its result back. A request that
  # offers no tools (a title or summary side call) just gets text.
  defp model_part(request, call) do
    if tool_offered?(request, call.name) and not answered?(request),
      do: %{functionCall: %{name: call.name, args: call.args}},
      else: %{text: "done"}
  end

  defp chunk(part),
    do: %{candidates: [%{content: %{role: "model", parts: [part]}, finishReason: "STOP"}]}

  defp tool_offered?(request, name) do
    request
    |> Map.get("tools", [])
    |> Enum.flat_map(&Map.get(&1, "functionDeclarations", []))
    |> Enum.any?(&(&1["name"] == name))
  end

  defp answered?(request) do
    request
    |> Map.get("contents", [])
    |> Enum.flat_map(&Map.get(&1, "parts", []))
    |> Enum.any?(&Map.has_key?(&1, "functionResponse"))
  end

  defp gunzip(%{"content-encoding" => "gzip"}, body), do: :zlib.gunzip(body)
  defp gunzip(_headers, body), do: body

  # A CA and a leaf for the Vertex host, both thrown away with `dir`.
  defp certificates(dir) do
    {:ok, _} = Application.ensure_all_started(:ssl)
    # EC: Go rejects the RSA certificates OTP generates ("missing NULL parameters").
    key = {:namedCurve, :secp256r1}
    san = {:Extension, {2, 5, 29, 17}, false, [dNSName: String.to_charlist(@vertex_host)]}
    chain = fn peer -> %{root: [key: key, digest: :sha256], intermediates: [], peer: peer} end

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: chain.(key: key, digest: :sha256, extensions: [san]),
        client_chain: chain.(key: key, digest: :sha256)
      })

    ca_file = Path.join(dir, "stub-ca.pem")

    pem =
      :public_key.pem_encode(
        Enum.map(Keyword.fetch!(client, :cacerts), &{:Certificate, &1, :not_encrypted})
      )

    File.write!(ca_file, pem)
    {Keyword.take(server, [:cert, :key, :cacerts]), ca_file}
  end
end
