defmodule Archeto.NodeAgent.ConnectionTimeoutTest do
  # bd-g0mrbi: a server that accepts TCP but never answers TLS must cost one bounded
  # attempt, not the whole restart grace.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Archeto.NodeAgent.{Config, Connection, Status, WsClient}

  setup do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    test = self()

    acceptor =
      spawn_link(fn ->
        accept_loop(listen, test)
      end)

    on_exit(fn ->
      :gen_tcp.close(listen)
      Process.unlink(acceptor)
    end)

    %{port: port}
  end

  defp accept_loop(listen, test) do
    case :gen_tcp.accept(listen) do
      {:ok, sock} ->
        send(test, {:accepted, sock})
        # Hold the socket open and say nothing.
        :gen_tcp.controlling_process(sock, spawn(fn -> Process.sleep(:infinity) end))
        accept_loop(listen, test)

      {:error, _} ->
        :ok
    end
  end

  test "WsClient.start abandons a TLS handshake that never answers", %{port: port} do
    {micros, result} =
      :timer.tc(fn ->
        WsClient.start(
          url: "wss://127.0.0.1:#{port}/socket/websocket",
          connect_timeout_ms: 5_000,
          handshake_timeout_ms: 300
        )
      end)

    assert {:error, {:handshake_timeout, 300}} = result
    assert micros < 3_000_000
    assert_received {:accepted, _}
  end

  test "Connection logs the failure and retries within the bound", %{port: port} do
    path = Path.join(System.tmp_dir!(), "status-#{System.unique_integer([:positive])}.json")
    status = start_supervised!({Status, path: path, name: :conn_timeout_status})

    config = %Config{
      primary_url: "https://127.0.0.1:#{port}",
      credential: "secret-credential",
      node_id: "n1",
      version: "0.0.0",
      handshake_timeout_ms: 200,
      backoff: [base: 10, max: 20]
    }

    previous = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: previous) end)

    log =
      capture_log([level: :debug], fn ->
        start_supervised!({Connection, config: config, status: status, name: :conn_timeout_conn})

        # Two accepted TCP connections = the first attempt was abandoned and retried.
        assert_receive {:accepted, _}, 2_000
        assert_receive {:accepted, _}, 2_000
      end)

    assert log =~ "connect attempt 1"
    assert log =~ "handshake_timeout"
    assert log =~ "connect attempt 2"
    refute log =~ "secret-credential"
    assert Connection.info(:conn_timeout_conn).attempt >= 1
  end

  test "WsClient abandons an upgrade that never answers and join returns :closed", %{port: port} do
    {:ok, client} =
      WsClient.start(
        url: "ws://127.0.0.1:#{port}/socket/websocket",
        connect_timeout_ms: 5_000,
        handshake_timeout_ms: 5_000,
        upgrade_timeout_ms: 300
      )

    {micros, result} = :timer.tc(fn -> WsClient.join(client, "node:n1", %{}) end)

    assert result == {:error, :closed}
    assert micros < 3_000_000
    assert_receive {:ws, ^client, :closed, {:upgrade_timeout, 300}}, 1_000
  end

  test "Connection retries after an upgrade timeout", %{port: port} do
    path = Path.join(System.tmp_dir!(), "status-#{System.unique_integer([:positive])}.json")
    status = start_supervised!({Status, path: path, name: :conn_upgrade_status})

    config = %Config{
      primary_url: "http://127.0.0.1:#{port}",
      credential: "secret-credential",
      node_id: "n1",
      version: "0.0.0",
      upgrade_timeout_ms: 200,
      backoff: [base: 10, max: 20]
    }

    previous = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: previous) end)

    log =
      capture_log([level: :debug], fn ->
        start_supervised!({Connection, config: config, status: status, name: :conn_upgrade_conn})
        assert_receive {:accepted, _}, 2_000
        assert_receive {:accepted, _}, 2_000
      end)

    assert log =~ "upgrade_timeout"
  end
end
