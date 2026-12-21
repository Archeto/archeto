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

  defp enroll!(name, kind \\ "machine") do
    {:ok, %{token: token}} = Nodes.mint_join_token([name: name, kind: kind], "operator:test")
    {:ok, resp} = Nodes.redeem_join_token(token, %{kind: kind})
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

  describe "after a fence and a primary restart (bd-19pjjy)" do
    # A real cluster controller's hello: kind cluster, run_hold/run_adopt, the pod it kept through
    # the fence listed as `fenced`.
    defp attach_restarted!(node, run_ids) do
      Registry.attach(node, self(), %{
        "agent_version" => "1.2.3",
        "proto" => 1,
        "kind" => "cluster",
        "caps" => %{"backend" => "k8s", "run_hold" => "quiesce", "run_adopt" => "attach"},
        "capacity" => %{"ceiling" => 4, "suggestion" => 4},
        "inventory" => %{
          "runs" => for(id <- run_ids, do: %{"id" => id, "state" => "running", "fenced" => true}),
          "retained" => []
        }
      })
    end

    test "a fenced run the new session only holds is taken, and lands in the home clone", c do
      %{node: node, credential: cred} = enroll!("restarted-cluster", "cluster")
      node = Nodes.get_node(node.id)
      run = run_row!(node, :working, "7")
      {:ok, %{pid: pid}} = attach_restarted!(node, [run.id])

      # the session holds no stream and no adopt happened
      assert :error = Session.checkout_context(pid, run.id)

      body = bundle!(c, run.id)
      conn = upload("/nodes/runs/#{run.id}/checkout", auth(cred), body)
      assert %{"head" => _} = json_response(conn, 200)
      assert File.read!(Path.join(c.home, "lib/salvaged.txt")) == "from the pod's emptyDir\n"
    end

    test "a node whose controller has not reconnected yet (no session) is taken too", c do
      %{node: node, credential: cred} = enroll!("quiet-cluster", "cluster")
      node = Nodes.get_node(node.id)
      run = run_row!(node, :working, "8")
      assert Registry.lookup(node.id) == nil

      body = bundle!(c, run.id)
      conn = upload("/nodes/runs/#{run.id}/checkout", auth(cred), body)
      assert %{"head" => _} = json_response(conn, 200)
      assert File.read!(Path.join(c.home, "lib/salvaged.txt")) == "from the pod's emptyDir\n"
    end

    test "fence, server restart, then the pod's final upload: the run resumes from it, not the periodic checkpoint",
         c do
      %{node: node, credential: cred} = enroll!("fenced-cluster", "cluster")
      node = Nodes.get_node(node.id)
      run = run_row!(node, :working, "12")

      # the periodic checkpoint the home clone holds when the primary goes away
      File.write!(Path.join(c.home, "lib/periodic.txt"), "tick 60\n")
      git!(c.home, ["add", "-A"])
      git!(c.home, ["commit", "-q", "-m", "periodic checkpoint"])
      periodic = git!(c.home, ["rev-parse", "HEAD"])

      # the node fenced (the primary was away past fence_after) and kept its pod; the restarted
      # primary's session answers `hold` for it, holds no stream, and no adopt happens
      {:ok, %{pid: pid, hello_ok: hello_ok}} = attach_restarted!(node, [run.id])
      assert hello_ok["runs"][run.id] == "hold"
      assert :error = Session.checkout_context(pid, run.id)

      # the server restarts again before the pod's SIGTERM upload: no session for the node
      Archeto.ProcessTeardown.stop_child(Archeto.Nodes.SessionSupervisor, pid)
      assert Registry.lookup(node.id) == nil

      # the pod's snapshotter uploads its final checkpoint (work past the periodic one)
      body = bundle!(c, run.id)
      conn = upload("/nodes/runs/#{run.id}/checkout", auth(cred), body)
      assert %{"head" => head} = json_response(conn, 200)

      # The ingest keeps the final work as the run's checkpoint and restores it as uncommitted
      # work on the branch tip (the periodic checkpoint's commit), which is what a resume of the
      # home clone starts from: the periodic commit alone would lose it.
      assert head == periodic
      assert git!(c.home, ["rev-parse", @branch]) == periodic
      assert git!(c.home, ["status", "--porcelain"]) =~ "lib/salvaged.txt"
      assert File.read!(Path.join(c.home, "lib/salvaged.txt")) == "from the pod's emptyDir\n"
      assert File.read!(Path.join(c.home, "lib/periodic.txt")) == "tick 60\n"

      # and the ingest's kept checkpoint (what `Nodes.Checkout.checkpoint_ref/1` names) holds it
      checkpoint = Archeto.Nodes.Checkout.checkpoint_ref(run.id)
      assert git!(c.home, ["show", "#{checkpoint}:lib/salvaged.txt"]) == "from the pod's emptyDir"
    end

    # The drill's row 6: Recovery's boot settle ran out before the fenced controller reconnected,
    # so the live row was stamped `node_lost`; the hello then got `unknown`, and the pod's
    # SIGTERM upload (the only copy of the work past the periodic checkpoint) got a 404.
    defp stamp_by_recovery!(run) do
      assert {:ok, report} =
               Archeto.Nodes.Recovery.await(
                 primary?: true,
                 adopt?: false,
                 total_timeout_ms: 50,
                 node_timeout_ms: 50,
                 cluster_settle_ms: 50
               )

      assert {:unreachable, _} = report[run.id]
      stamped = Ash.get!(Run, run.id)
      assert stamped.state == :finished and stamped.stop_category == "node_lost"
      stamped
    end

    defp hello_unknown!(node, run) do
      # as `Backend.K8s.hello/2` sends it, `run_hold` included
      {:ok, %{hello_ok: hello_ok}} =
        Registry.attach(node, self(), %{
          "agent_version" => "1.2.3",
          "proto" => 1,
          "kind" => "cluster",
          "caps" => %{"backend" => "k8s", "run_hold" => "quiesce", "run_adopt" => "attach"},
          "capacity" => %{"ceiling" => 4, "suggestion" => 4},
          "inventory" => %{
            "runs" => [%{"id" => run.id, "state" => "running", "fenced" => true}],
            "retained" => []
          }
        })

      assert hello_ok["runs"][run.id] == "unknown"
    end

    test "a run Recovery stamped node_lost still takes the node's final upload until a resume starts",
         c do
      %{node: node, credential: cred} = enroll!("lost-cluster", "cluster")
      node = Nodes.get_node(node.id)
      run = run_row!(node, :working, "13")

      File.write!(Path.join(c.home, "lib/periodic.txt"), "tick 60\n")
      git!(c.home, ["add", "-A"])
      git!(c.home, ["commit", "-q", "-m", "periodic checkpoint"])
      periodic = git!(c.home, ["rev-parse", "HEAD"])

      stamp_by_recovery!(run)
      hello_unknown!(node, run)

      body = bundle!(c, run.id)
      conn = upload("/nodes/runs/#{run.id}/checkout", auth(cred), body)
      assert %{"head" => ^periodic} = json_response(conn, 200)

      # the home clone a resume reads holds the final work, not just the periodic checkpoint
      assert File.read!(Path.join(c.home, "lib/salvaged.txt")) == "from the pod's emptyDir\n"
      assert File.read!(Path.join(c.home, "lib/periodic.txt")) == "tick 60\n"
      checkpoint = Archeto.Nodes.Checkout.checkpoint_ref(run.id)
      assert git!(c.home, ["show", "#{checkpoint}:lib/salvaged.txt"]) == "from the pod's emptyDir"
    end

    test "once a later run of the task exists (the resume started), the upload is refused", c do
      %{node: node, credential: cred} = enroll!("resumed-cluster", "cluster")
      node = Nodes.get_node(node.id)
      run = run_row!(node, :working, "14")
      stamp_by_recovery!(run)

      resumed =
        Ash.create!(Run, %{
          task_id: run.task_id,
          base_task_id: run.base_task_id,
          repo: "trib/repo",
          kind: :implement,
          provider: "claude",
          state: :starting,
          started_at: DateTime.utc_now()
        })

      assert resumed.id != run.id
      body = bundle!(c, run.id)
      assert upload("/nodes/runs/#{run.id}/checkout", auth(cred), body).status == 404
      refute File.exists?(Path.join(c.home, "lib/salvaged.txt"))
    end

    test "a node_lost run is refused to another node, and any other finished run to its own", c do
      %{node: node, credential: cred} = enroll!("lost-own", "cluster")
      node = Nodes.get_node(node.id)
      run = run_row!(node, :working, "15")
      stamp_by_recovery!(run)

      # the other cluster node (it has a session) is refused
      body = bundle!(c, run.id)
      assert upload("/nodes/runs/#{run.id}/checkout", c.cluster_auth, body).status == 404

      # a run that ended some other way (succeeded, or interrupted but not node_lost)
      for {tag, attrs} <- [
            {"16", %{outcome: :succeeded}},
            {"17", %{outcome: :interrupted, stop_category: "user"}},
            {"18", %{outcome: :failed, stop_category: "node_lost"}}
          ] do
        done = run_row!(node, :working, tag)

        Ash.update!(done, Map.merge(%{state: :finished, completed_at: DateTime.utc_now()}, attrs),
          action: :update
        )

        assert upload("/nodes/runs/#{done.id}/checkout", auth(cred), body).status == 404
      end

      refute File.exists?(Path.join(c.home, "lib/salvaged.txt"))
    end

    test "with no session, another node, a finished row and a machine node are refused", c do
      %{node: quiet, credential: quiet_cred} = enroll!("quiet-cluster-2", "cluster")
      %{credential: cred} = enroll!("quiet-cluster-3", "cluster")
      %{node: quiet_machine, credential: machine_cred} = enroll!("quiet-machine", "machine")

      theirs = run_row!(Nodes.get_node(quiet.id), :working, "9")
      done = run_row!(Nodes.get_node(quiet.id), :finished, "10")
      on_machine = run_row!(Nodes.get_node(quiet_machine.id), :working, "11")
      body = bundle!(c, theirs.id)

      # another cluster node (this one has a session) cannot upload for `theirs`
      assert upload("/nodes/runs/#{theirs.id}/checkout", c.cluster_auth, body).status == 404
      # nor a quiet cluster node whose row it is not
      assert upload("/nodes/runs/#{theirs.id}/checkout", auth(cred), body).status == 404
      assert upload("/nodes/runs/#{done.id}/checkout", auth(cred), body).status == 404
      # nor its own node, for a row that is no longer live
      assert upload("/nodes/runs/#{done.id}/checkout", auth(quiet_cred), body).status == 404
      # a machine node with no session has no such fallback
      assert upload("/nodes/runs/#{on_machine.id}/checkout", auth(machine_cred), body).status ==
               404

      refute File.exists?(Path.join(c.home, "lib/salvaged.txt"))
    end
  end

  test "the seed endpoint is not opened by it", c do
    run = run_row!(c.cluster, :working, "5")
    assert request(:get, "/nodes/runs/#{run.id}/seed.bundle", c.cluster_auth).status == 404
  end
end
