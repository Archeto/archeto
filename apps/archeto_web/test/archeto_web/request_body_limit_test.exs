defmodule ArchetoWeb.RequestBodyLimitTest do
  @moduledoc """
  The endpoint parses JSON bodies up to 8 MB.

  Plug 1.21 lowered `Plug.Parsers.JSON`'s default to 1 MB. Attachment uploads
  (`arb ticket attach`, the `ticket_attach` MCP tool) send base64 batches well
  above that, so the limit is set explicitly on the endpoint.
  """
  use ArchetoWeb.ConnCase, async: true

  defp post_json(conn, bytes) do
    body = Jason.encode!(%{"data" => String.duplicate("a", bytes)})

    conn
    |> put_req_header("content-type", "application/json")
    |> post("/mcp", body)
  end

  test "parses a JSON body above Plug's 1 MB default", %{conn: conn} do
    conn = post_json(conn, 6_000_000)

    assert byte_size(conn.body_params["data"]) == 6_000_000
  end

  test "refuses a JSON body above 8 MB", %{conn: conn} do
    assert_error_sent 413, fn -> post_json(conn, 8_100_000) end
  end
end
