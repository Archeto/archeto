defmodule ArchetoWeb.NodeCheckoutSalvageTest do
  @moduledoc """
  bd-zeyh6x: a cluster node's snapshotter uploads a checkpoint for a run the restarted
  primary's session does not hold. `PUT /nodes/runs/:run/checkout` takes it for a run whose
  live row names the calling cluster node (`Archeto.Nodes.Salvage`), and still refuses every
  other caller.

  The bundle is built through a regular placed run on a podman node (the seed + `Shadow`
  recipe of `NodeCheckoutTest`); the cluster node then uploads it for a run it never placed.
  """
  use ArchetoWeb.ConnCase, async: false

  import ArchetoWeb.NodeFixtures

  alias Archeto.NodeAgent.Checkout, as: Shadow
  alias Archeto.Nodes
  alias Archeto.Nodes.{RateLimit, Registry, Session}
  alias Archeto.Workers.Run

  @moduletag :tmp_dir
  @branch "arbiter/run"
  @placed "run-placed"

  setup %{tmp_dir: tmp} do
    use_data_home!(Path.join(tmp, "data"))
    RateLimit.reset()
    Application.put_env(:archeto, :node_primary_version, "1.2.3")
    home = Path.join(tmp, "home")
    base = home!(home)

    Application.put_env(:archeto, :nodes_salvage,
      context_fun: fn _run ->
        {:ok, %{home: home, branch: @branch, base: "main", seeded_paths: []}}
      end
    )

    on_exit(fn ->
      Application.delete_env(:archeto, :node_primary_version)
      Application.delete_env(:archeto, :nodes_salvage)

      for {pid, _} <- Registry.list(),
          do: Archeto.ProcessTeardown.stop_child(Archeto.Nodes.SessionSupervisor, pid)
    end)

    %{node: machine, credential: machine_cred} = enroll!("machine-node")
    %{node: cluster, credential: cluster_cred} = enroll!("cluster-node")
    %{node: other, credential: other_cred} = enroll!("other-cluster-node")
    machine = Nodes.get_node(machine.id)
    cluster = Nodes.get_node(cluster.id)
    other = Nodes.get_node(other.id)

    {:ok, %{pid: machine_pid}} = attach!(machine, "podman")
    {:ok, %{pid: _}} = attach!(cluster, "k8s")
    {:ok, %{pid: _}} = attach!(other, "k8s")

    ctx = %{home: home, branch: @branch, base: "main", seeded_paths: [], config_dir: tmp}
    place!(machine_pid, @placed, ctx)

    %{
      tmp: tmp,
      home: home,
      base: base,
      cluster: cluster,
      other: other,
      machine: machine,
      machine_auth: auth(machine_cred),
      cluster_auth: auth(cluster_cred),
      other_auth: auth(other_cred)
    }
  end

  defp enroll!(name) do
    {:ok, %{token: token}} = Nodes.mint_join_token([name: name], "operator:test")
    {:ok, resp} = Nodes.redeem_join_token(token)
    resp
  end

  defp attach!(node, backend) do
    Registry.attach(node, self(), %{
      "agent_version" => "1.2.3",
      "proto" => 1,
      "arch" => "x86_64",
      "caps" => %{"backend" => backend},
      "capacity" => %{"cpus" => 8, "mem_total" => 16_000_000_000, "suggestion" => 4},
      "runs" => []
    })
  end

  defp place!(pid, run, ctx) do
    owner = self()
    task = Task.async(fn -> Session.assign(pid, run, %{"run" => run}, owner, checkout: ctx) end)
    assert_receive {:node_session, {:push, "assign", _}}
    Session.node_event(pid, "run.ready", %{"run" => run})
    assert {:ok, _} = Task.await(task)
  end

  defp auth(credential), do: [{"authorization", "Bearer #{credential}"}]

  defp request(method, path, headers, body \\ nil) do
    headers
    |> Enum.reduce(Phoenix.ConnTest.build_conn(), fn {k, v}, c -> put_req_header(c, k, v) end)
    |> Phoenix.ConnTest.dispatch(@endpoint, method, path, body)
  end

  defp upload(path, headers, body),
    do:
      request(
        :put,
        path,
        [{"content-type", "application/x-git-bundle"}, {"content-length", "#{byte_size(body)}"}] ++
          headers,
        body
      )

  defp git!(dir, args) do
    {out, 0} =
      System.cmd("git", args,
        cd: dir,
        env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_SYSTEM", "/dev/null"}],
        stderr_to_stdout: true
      )

    String.trim_trailing(out)
  end

  defp home!(home) do
    File.mkdir_p!(Path.join(home, "lib"))
    git!(home, ["init", "-q", "-b", "main"])
    git!(home, ["config", "user.email", "t@example.com"])
    git!(home, ["config", "user.name", "t"])
    File.write!(Path.join(home, "lib/a.txt"), "a\n")
    git!(home, ["add", "-A"])
    git!(home, ["commit", "-q", "-m", "base"])
    base = git!(home, ["rev-parse", "HEAD"])
    git!(home, ["checkout", "-q", "-b", @branch])
    base
  end

  # The node side: the seed through the placed run, then a bundle of new work.
  defp bundle!(c, run_id) do
    conn = request(:get, "/nodes/runs/#{@placed}/seed.bundle", c.machine_auth)
    assert conn.status == 200
    seed = Path.join(c.tmp, "seed.bundle")
    File.write!(seed, conn.resp_body)

    {:ok, info} =
      Shadow.seed(%{
        store: Path.join(c.tmp, "node/store.git"),
        shadow: Path.join(c.tmp, "node/shadow"),
        bundle: seed,
        run: @placed,
        branch: @branch,
        base: "main"
      })

    shadow = Path.join(c.tmp, "node/shadow")
    File.write!(Path.join(shadow, "lib/salvaged.txt"), "from the pod's emptyDir\n")
    dest = Path.join(c.tmp, "up.bundle")

    {:ok, up} =
      Shadow.package(%{
        shadow: shadow,
        run: run_id,
        branch: @branch,
        known: info.known,
        dest: dest
      })

    File.read!(up.path)
  end

  defp run_row!(node, state, tag) do
    Ash.create!(Run, %{
      task_id: "bd-salvage-#{tag}",
      base_task_id: "bd-salvage",
      repo: "trib/repo",
      kind: :implement,
      provider: "claude",
      state: state,
      node_id: node.id,
      started_at: DateTime.utc_now()
    })
  end

  test "a cluster node's checkpoint for a live run its session does not hold is ingested", c do
    run = run_row!(c.cluster, :working, "1")
    body = bundle!(c, run.id)

    conn = upload("/nodes/runs/#{run.id}/checkout", c.cluster_auth, body)
    assert %{"head" => _} = json_response(conn, 200)
    assert File.read!(Path.join(c.home, "lib/salvaged.txt")) == "from the pod's emptyDir\n"
  end

  test "a run whose row is finished, or names another node, is refused", c do
    done = run_row!(c.cluster, :finished, "2")
    theirs = run_row!(c.other, :working, "3")
    body = bundle!(c, done.id)

    assert upload("/nodes/runs/#{done.id}/checkout", c.cluster_auth, body).status == 404
    assert upload("/nodes/runs/#{theirs.id}/checkout", c.cluster_auth, body).status == 404
    refute File.exists?(Path.join(c.home, "lib/salvaged.txt"))
  end

  test "a machine node gets no such fallback", c do
    run = run_row!(c.machine, :working, "4")
    body = bundle!(c, run.id)
    assert upload("/nodes/runs/#{run.id}/checkout", c.machine_auth, body).status == 404
  end

  test "a review run's checkout is refused (read-only), not ingested into the home clone", c do
    review =
      Ash.create!(Run, %{
        task_id: "bd-salvage-6#review",
        base_task_id: "bd-salvage",
        repo: "trib/repo",
        kind: :review,
        provider: "claude",
        state: :working,
        node_id: c.cluster.id,
        started_at: DateTime.utc_now()
      })

    body = bundle!(c, review.id)

    conn = upload("/nodes/runs/#{review.id}/checkout", c.cluster_auth, body)
    assert conn.status == 403
    refute File.exists?(Path.join(c.home, "lib/salvaged.txt"))
  end

  test "the seed endpoint is not opened by it", c do
    run = run_row!(c.cluster, :working, "5")
    assert request(:get, "/nodes/runs/#{run.id}/seed.bundle", c.cluster_auth).status == 404
  end
end
