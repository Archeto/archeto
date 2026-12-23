defmodule Archeto.NodeAgent.ReferencesTest do
  @moduledoc "bd-yonpn9: the node agent's download of one reference archive."
  use ExUnit.Case, async: true

  alias Archeto.NodeAgent.{Config, References}

  @moduletag :tmp_dir

  defp config(plug) do
    %Config{
      node_home: "/nonexistent",
      credential: "arbn_x.y",
      primary_url: "http://primary.test",
      node_id: "n1",
      req_options: [plug: plug]
    }
  end

  test "asks the primary for the run's reference with the node credential", %{tmp_dir: tmp} do
    test = self()

    plug = fn conn ->
      send(
        test,
        {:asked, conn.method, conn.request_path, Plug.Conn.get_req_header(conn, "authorization")}
      )

      Plug.Conn.send_resp(conn, 200, "archive bytes")
    end

    dest = Path.join(tmp, "a.tar.gz")

    assert :ok = References.fetch(config(plug), "r1", "0-lib", dest)
    assert_received {:asked, "GET", "/nodes/runs/r1/references/0-lib", ["Bearer arbn_x.y"]}
    assert File.read!(dest) == "archive bytes"
  end

  test "anything but a 200 is an error and leaves no file", %{tmp_dir: tmp} do
    plug = fn conn -> Plug.Conn.send_resp(conn, 404, "not found") end
    dest = Path.join(tmp, "a.tar.gz")

    assert {:error, {:http, 404}} = References.fetch(config(plug), "r1", "0-lib", dest)
    refute File.exists?(dest)
  end
end
