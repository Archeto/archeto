defmodule ArchetoWeb.NodeReferenceTest do
  @moduledoc """
  bd-yonpn9 (A2): `GET /nodes/runs/:run/references/:name`, over the real router,
  `Session` and `Archeto.Worker.ReferenceArchive`: the tar.gz of a reference
  mount goes only to the node that holds the run, and only for a mount pinned
  for that run.
  """
  use ArchetoWeb.ConnCase, async: false

  import ArchetoWeb.NodeFixtures

  alias Archeto.NodeAgent.{Config, References}
  alias Archeto.Nodes
  alias Archeto.Nodes.{RateLimit, Registry, Session}
  alias Archeto.Test.ReferenceTree
  alias Archeto.Worker.ReferenceArchive

  @run "run-1"

  setup do
    tmp = Path.join(System.tmp_dir!(), "node-ref-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> ReferenceArchive.remove(tmp) end)

    use_data_home!(Path.join(tmp, "data"))
    RateLimit.reset()
    Application.put_env(:archeto, :node_primary_version, "1.2.3")
    on_exit(fn -> Application.delete_env(:archeto, :node_primary_version) end)

    on_exit(fn ->
      for {pid, _} <- Registry.list(),
          do: Archeto.ProcessTeardown.stop_child(Archeto.Nodes.SessionSupervisor, pid)
    end)

    %{node: node, credential: credential} = enroll!("ref-node")
    %{node: other, credential: other_credential} = enroll!("ref-other-node")
    {:ok, %{pid: pid}} = attach!(Nodes.get_node(node.id))
    {:ok, %{pid: other_pid}} = attach!(Nodes.get_node(other.id))

    mine = tree!(Path.join(tmp, "mine"), "mine\n")
    theirs = tree!(Path.join(tmp, "theirs"), "theirs\n")
    place!(pid, @run, %{"0-specs" => mine})
    place!(other_pid, "run-2", %{"1-client" => theirs})

    %{
      tmp: tmp,
      pid: pid,
      mine: mine,
      auth: auth(credential),
      credential: credential,
      other_auth: auth(other_credential)
    }
  end

  defp enroll!(name) do
    {:ok, %{token: token}} = Nodes.mint_join_token([name: name], "operator:test")
    {:ok, resp} = Nodes.redeem_join_token(token)
    resp
  end

  defp attach!(node) do
    Registry.attach(node, self(), %{
      "agent_version" => "1.2.3",
      "proto" => 1,
      "arch" => "x86_64",
      "caps" => %{"backend" => "podman"},
      "capacity" => %{"cpus" => 8, "mem_total" => 16_000_000_000, "suggestion" => 4},
      "runs" => []
    })
  end

  defp place!(pid, run, references) do
    owner = self()

    mounts =
      for {name, path} <- references,
          do: %{"kind" => "reference", "name" => name, "path" => path}

    task =
      Task.async(fn ->
        Session.assign(pid, run, %{"run" => run, "mounts" => mounts}, owner)
      end)

    assert_receive {:node_session, {:push, "assign", _}}
    Session.node_event(pid, "run.ready", %{"run" => run})
    assert {:ok, _} = Task.await(task)
  end

  defp tree!(root, body) do
    File.mkdir_p!(Path.join(root, "docs"))
    File.write!(Path.join(root, "docs/spec.md"), body)
    ReferenceTree.freeze!(root)
    root
  end

  defp auth(credential), do: [{"authorization", "Bearer #{credential}"}]

  defp download(run, name, headers) do
    headers
    |> Enum.reduce(Phoenix.ConnTest.build_conn(), fn {k, v}, c -> put_req_header(c, k, v) end)
    |> Phoenix.ConnTest.dispatch(@endpoint, :get, "/nodes/runs/#{run}/references/#{name}", nil)
  end

  test "the node holding the run gets the tree as a tar.gz", c do
    conn = download(@run, "0-specs", c.auth)

    assert conn.status == 200
    assert get_resp_header(conn, "content-type") |> hd() =~ "application/gzip"
    assert get_resp_header(conn, "cache-control") == ["no-store"]

    archive = Path.join(c.tmp, "got.tar.gz")
    File.write!(archive, conn.resp_body)
    out = Path.join(c.tmp, "got")
    assert :ok = ReferenceArchive.unpack(archive, out)
    assert ReferenceTree.snapshot(out) == ReferenceTree.snapshot(c.mine)

    # no scratch file is left behind
    assert Path.wildcard(Path.join(c.tmp, "data/node-checkout/ref-*")) == []
  end

  test "another node cannot read it", c do
    assert download(@run, "0-specs", c.other_auth).status == 404
  end

  test "only a reference pinned for that run", c do
    # pinned, but for the other node's run
    assert download(@run, "1-client", c.auth).status == 404
    assert download("run-2", "1-client", c.auth).status == 404
    assert download(@run, "0-nope", c.auth).status == 404
    assert download("run-9", "0-specs", c.auth).status == 404
  end

  test "a name that is not a reference name is a 404", c do
    for name <- ["specs", "..", "0-a%2F..%2F..", "%2E%2E"] do
      assert download(@run, name, c.auth).status == 404, name
    end
  end

  test "needs a node credential", _c do
    assert download(@run, "0-specs", []).status == 401
  end

  # The node agent's own download and unpack, against this route: the two halves
  # agree on the URL, the credential and the archive.
  test "the node agent seeds its run directory from this route", c do
    config = %Config{
      node_home: c.tmp,
      credential: c.credential,
      primary_url: "http://www.example.com",
      req_options: [plug: @endpoint]
    }

    mount = %{kind: "reference", name: "0-specs", path: c.mine}

    assert {:ok, [{host, path}]} =
             References.seed(config, @run, [mount], Path.join(c.tmp, "node-run"), [])

    assert path == c.mine
    assert ReferenceTree.snapshot(host) == ReferenceTree.snapshot(c.mine)

    assert {:error, {"1-client", {:http, 404}}} =
             References.seed(
               config,
               @run,
               [%{mount | name: "1-client"}],
               Path.join(c.tmp, "node-run-2"),
               []
             )
  end

  test "a run the node no longer holds has no references", c do
    :ok = Session.release_run(c.pid, @run)
    assert download(@run, "0-specs", c.auth).status == 404
  end

  test "a tree that is gone from the primary is a 404, not an empty archive", c do
    ReferenceArchive.remove(c.mine)
    assert download(@run, "0-specs", c.auth).status == 404
  end
end
