defmodule Archeto.Worker.OfflineCommandRemoteTest do
  @moduledoc """
  bd-766yji: `OfflineCommand` on a machine node or a cluster: a command-only run
  with no agent session. The node's half is tested in `NodeAgent.RunTest` and
  `NodeAgent.K8s.PodSpecOfflineTest`; here the executor is a fake.
  """
  use Archeto.DataCase, async: false

  alias Archeto.Config.Paths
  alias Archeto.NodeAgent.RunSpec
  alias Archeto.Nodes
  alias Archeto.Nodes.Placement
  alias Archeto.Test.OfflineFakeExecutor, as: Fake
  alias Archeto.Test.OfflineFakes
  alias Archeto.Worker.OfflineCommand

  @ref "reg.example/w@sha256:" <> String.duplicate("a", 64)

  setup do
    # Not ExUnit's `tmp_dir`: it keeps a test name's `,` and `:`, which no run spec
    # path may hold.
    dir = Path.join(System.tmp_dir!(), "offline-remote-1474")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    previous = Application.fetch_env(:archeto, :data_dir)
    Application.put_env(:archeto, :data_dir, Path.join(dir, "data"))

    on_exit(fn ->
      case previous do
        {:ok, v} -> Application.put_env(:archeto, :data_dir, v)
        :error -> Application.delete_env(:archeto, :data_dir)
      end
    end)

    checkout = OfflineFakes.repo!(Path.join(dir, "repo"), %{"sub/a.txt" => "a\n"})
    OfflineFakes.git!(checkout, ["checkout", "-qb", "feature/x"])
    OfflineFakes.git!(checkout, ["config", "arbiter.branch", "feature/x"])

    %{checkout: checkout, node: row(), dir: dir}
  end

  defp row(overrides \\ %{}) do
    Map.merge(
      %{
        id: "node-1",
        name: "box",
        kind: :machine,
        state: :online,
        health: :ready,
        live: 0,
        max: 2,
        capacity: %{},
        caps: %{"image" => "registry", "offline_command" => true}
      },
      overrides
    )
  end

  defp run(ctx, request \\ %{}, opts \\ []) do
    node = Keyword.get(opts, :node, ctx.node)

    %{
      checkout: ctx.checkout,
      command: "mix test",
      timeout_s: 60,
      placement: {:node, node},
      task_id: "bd-t"
    }
    |> Map.merge(request)
    |> OfflineCommand.run(
      Keyword.merge(
        [
          executor: Fake,
          nodes: [node],
          image: "localhost/x:1",
          publish: [stub: fn _ctx -> {:ok, %{ref: @ref}} end]
        ],
        Keyword.delete(opts, :node)
      )
    )
  end

  defp spec do
    {_node, spec, _opts} = Fake.prepared()
    spec
  end

  test "the answer is the run's exit status, its output and a duration", ctx do
    Fake.script(%{lines: ["one", "two"], exit: 3})

    assert {:ok, result} = run(ctx)
    assert %{exit_status: 3, output: "one\ntwo\n", timed_out?: false} = result
    assert is_integer(result.duration_ms)
    assert Fake.calls() == [:release]
  end

  test "the run is command-only: no network, no credential, a read-only checkout", ctx do
    assert {:ok, %{exit_status: 0}} = run(ctx, %{cwd: "sub"})
    spec = spec()

    assert spec["network"] == "none"
    assert spec["secrets"] == %{}
    refute Map.has_key?(spec, "secret_files")
    assert spec["bridges"] == []
    assert spec["env"] == %{"HEX_OFFLINE" => "1"}
    assert spec["services"] == []
    assert spec["image"]["ref"] == @ref
    assert spec["cwd"] == ctx.checkout
    assert spec["checkout"] == %{"branch" => "feature/x", "base" => "main", "read_only" => true}
    assert spec["offline"] == %{"timeout_s" => 60, "writable" => ["_build", "deps"]}

    assert Enum.map(spec["mounts"], & &1["kind"]) == ["worktree", "home", "tmp"]
    refute Enum.any?(spec["mounts"], &Map.has_key?(&1, "files"))

    assert ["sh", "-c", _script, _marker, cwd, "60", "mix test"] = spec["command"]
    assert cwd == Path.join(ctx.checkout, "sub")

    # what the node's allowlist accepts, after the wire
    wire = spec |> Jason.encode!() |> Jason.decode!()
    assert {:ok, %RunSpec{offline: %{timeout_s: 60}, secrets: secrets}} = RunSpec.validate(wire)
    assert secrets == %{}

    {_node, _spec, opts} = Fake.prepared()
    assert %{read_only?: true, branch: "feature/x", home: home} = opts[:checkout]
    assert home == ctx.checkout
  end

  test "the repo's safe seed paths are writable too", ctx do
    seeds = ["priv/plts", "../x", "/etc", ".git/hooks", "_build/test", "a:b"]
    workspace = %{config: %{"worker" => %{"seed_paths" => seeds}}}

    assert {:ok, _} = run(ctx, %{workspace: workspace}, base_branch: "main")
    assert spec()["offline"]["writable"] == ["_build", "deps", "priv/plts"]
  end

  test "a cluster node runs the same command-only run", ctx do
    assert {:ok, %{exit_status: 0}} = run(ctx, %{}, node: row(%{kind: :cluster}))
    assert spec()["network"] == "none"
    assert spec()["offline"]["timeout_s"] == 60
  end

  test "a run past its limit is stopped, not waited for", ctx do
    Fake.script(%{lines: ["started"], exit: :hang})

    assert {:ok, %{exit_status: 124, timed_out?: true, output: "started\n"}} =
             run(ctx, %{timeout_s: 1}, deadline_grace_ms: 0)

    assert Fake.calls() == [:stop, :release]
  end

  test "a container that never ran the command is unavailable", ctx do
    Fake.script(%{marker?: false, lines: ["no such image"], exit: 125})

    assert {:unavailable, {:run_failed, message}} = run(ctx)
    assert message =~ "no such image"
  end

  test "a lost node is unavailable, whatever exit it reports", ctx do
    Fake.script(%{outcome: %{node_lost?: true}, exit: 1})
    assert {:unavailable, :node_lost} = run(ctx)
  end

  test "a node's refusal is unavailable and gives the slot back", ctx do
    Fake.script(%{prepare: {:error, :not_connected}})

    assert {:unavailable, {:node_refused, :not_connected}} = run(ctx)
    assert Placement.reservations() == []
    assert Fake.calls() == []
  end

  test "the run takes a slot on the node and gives it back, temp dir included", ctx do
    assert {:ok, _} = run(ctx)

    assert [%{node: "node-1", task_id: run_id}] = Fake.reserved()
    assert run_id == spec()["run"]
    assert Placement.reservations() == []

    tmp = Enum.find(spec()["mounts"], &(&1["kind"] == "tmp"))["path"]
    refute File.exists?(tmp)
    refute File.exists?(Path.dirname(tmp))
    assert String.starts_with?(tmp, Paths.worker_tmp_root())
  end

  test "a full node takes nothing", ctx do
    assert {:unavailable, :no_node_capacity} = run(ctx, %{}, node: row(%{live: 2}))
    assert Fake.prepared() == nil
  end

  test "the node's current row decides, not the one the caller held", ctx do
    assert {:unavailable, :no_node_capacity} = run(ctx, %{}, nodes: [row(%{live: 2})])
  end

  test "a node that is gone, draining or degraded takes nothing", ctx do
    assert {:unavailable, {:node_unavailable, "box"}} = run(ctx, %{}, nodes: [])

    assert {:unavailable, {:node_unavailable, "box"}} =
             run(ctx, %{}, node: row(%{state: :draining}))

    assert {:unavailable, {:node_unavailable, "box"}} =
             run(ctx, %{}, node: row(%{health: :unhealthy}))

    assert Fake.prepared() == nil
  end

  test "an agent that predates offline runs is not sent one", ctx do
    node = row(%{caps: %{"image" => "registry"}})

    assert {:unavailable, {:node_lacks_offline_command, "box"}} = run(ctx, %{}, node: node)
    assert Fake.prepared() == nil
  end

  # The override lets the operator run agents there; it cannot make "no network" true.
  test "a cluster that does not enforce NetworkPolicy takes nothing, override or not", ctx do
    node =
      row(%{kind: :cluster, degraded: ["netpol_unenforced"], allow_unenforced_network: true})

    assert {:unavailable, {:node_network_unenforced, "box"}} = run(ctx, %{}, node: node)
    assert Fake.prepared() == nil
  end

  test "a checkout that is not a private clone cannot be sent", %{dir: dir} = ctx do
    plain = OfflineFakes.repo!(Path.join(dir, "plain"))

    assert {:unavailable, :checkout_not_a_private_clone} = run(ctx, %{checkout: plain})
    assert Fake.prepared() == nil
  end

  test "a repo's test services travel as presets, to a node that has them", ctx do
    node = row(%{caps: %{"image" => "registry", "offline_command" => true}})

    assert {:unavailable, {:node_lacks_test_services, "box"}} =
             run(ctx, %{}, node: node, services: [:postgres])

    assert Fake.prepared() == nil

    node = put_in(node.caps["test_services"], ["postgres"])
    assert {:ok, _} = run(ctx, %{}, node: node, services: [:postgres])
    assert spec()["services"] == [%{"preset" => "postgres"}]
    assert spec()["env"]["HEX_OFFLINE"] == "1"
  end

  test "each run is recorded on the node's audit trail", ctx do
    Fake.script(%{exit: 2})
    assert {:ok, _} = run(ctx)

    assert [event] = Nodes.events(kind: :offline_command)
    assert event.node_id == "node-1"

    assert %{"task" => "bd-t", "outcome" => "exited", "exit_status" => 2, "timed_out" => false} =
             event.detail

    assert event.detail["run"] == spec()["run"]
    refute inspect(event.detail) =~ "mix test"
  end

  test "a run that could not be made is recorded too", ctx do
    Fake.script(%{prepare: {:error, :not_connected}})
    assert {:unavailable, _} = run(ctx)

    assert [%{detail: %{"outcome" => "unavailable", "reason" => reason}}] =
             Nodes.events(kind: :offline_command)

    assert reason =~ "not_connected"
  end
end
