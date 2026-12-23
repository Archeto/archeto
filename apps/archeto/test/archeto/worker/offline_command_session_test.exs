defmodule Archeto.Worker.OfflineCommandSessionTest do
  @moduledoc """
  bd-766yji: `OfflineCommand` on a node over the parts production uses: the
  enrolled node's row, `Executor.Node` and its real `Nodes.Session`. The test
  process stands in for the node's channel.
  """
  use Archeto.DataCase, async: false

  alias Archeto.NodeAgent.RunSpec
  alias Archeto.Nodes
  alias Archeto.Nodes.{Placement, Registry, Session, StdoutFrame}
  alias Archeto.Test.OfflineFakes
  alias Archeto.Worker.OfflineCommand

  @version "1.2.3"
  @ref "reg.example/w@sha256:" <> String.duplicate("a", 64)

  setup do
    # Not ExUnit's `tmp_dir`: see `OfflineCommandRemoteTest`.
    dir = Path.join(System.tmp_dir!(), "offline-session-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    for {key, value} <- [node_primary_version: @version, data_dir: Path.join(dir, "data")] do
      previous = Application.fetch_env(:archeto, key)
      Application.put_env(:archeto, key, value)

      on_exit(fn ->
        case previous do
          {:ok, v} -> Application.put_env(:archeto, key, v)
          :error -> Application.delete_env(:archeto, key)
        end
      end)
    end

    on_exit(fn ->
      for {pid, _} <- Registry.list(),
          do: Archeto.ProcessTeardown.stop_child(Archeto.Nodes.SessionSupervisor, pid)
    end)

    checkout = OfflineFakes.repo!(Path.join(dir, "repo"))
    OfflineFakes.git!(checkout, ["checkout", "-qb", "feature/x"])
    OfflineFakes.git!(checkout, ["config", "arbiter.branch", "feature/x"])

    {:ok, %{token: token}} = Nodes.mint_join_token([name: "offline-node"], "operator:test")
    {:ok, %{node: node}} = Nodes.redeem_join_token(token)

    hello = %{
      "agent_version" => @version,
      "proto" => 1,
      "caps" => %{"backend" => "podman", "image" => "registry", "offline_command" => true},
      "capacity" => %{"cpus" => 8, "mem_total" => 16_000_000_000, "suggestion" => 2},
      "runs" => []
    }

    {:ok, %{pid: pid}} = Registry.attach(node, self(), hello, tick_ms: :infinity)

    %{node: node, session: pid, checkout: checkout}
  end

  defp run_async(ctx) do
    request = %{
      checkout: ctx.checkout,
      command: "mix test",
      timeout_s: 60,
      placement: {:node, %{id: ctx.node.id, name: ctx.node.name}},
      task_id: "bd-t"
    }

    opts = [image: "localhost/x:1", publish: [stub: fn _ -> {:ok, %{ref: @ref}} end]]
    Task.async(fn -> OfflineCommand.run(request, opts) end)
  end

  defp assigned do
    assert_receive {:node_session, {:push, "assign", %{"run" => run, "spec" => spec}}}, 5_000
    {run, spec}
  end

  test "the spec reaches the node and its output and exit status come back", ctx do
    task = run_async(ctx)
    {run, spec} = assigned()

    wire = spec |> Jason.encode!() |> Jason.decode!()
    assert wire["network"] == "none"

    assert {:ok, %RunSpec{secrets: secrets, offline: offline}} =
             RunSpec.validate(wire)

    assert secrets == %{}
    assert offline.timeout_s == 60
    assert [%{node: node_id}] = Placement.reservations()
    assert node_id == ctx.node.id

    ["sh", "-c", _script, marker | _] = wire["command"]
    output = marker <> "\nrunning\n3 tests, 1 failure\n"

    Session.node_event(ctx.session, "run.ready", %{"run" => run})

    Session.node_event(
      ctx.session,
      "stdout",
      {:binary, StdoutFrame.encode(run, 0, output)}
    )

    Session.node_event(ctx.session, "exit", %{
      "run" => run,
      "status" => 2,
      "oom" => false,
      "size" => byte_size(output)
    })

    assert {:ok, %{exit_status: 2, output: "running\n3 tests, 1 failure\n", timed_out?: false}} =
             Task.await(task, 10_000)

    assert Placement.reservations() == []
    refute Session.run_live?(ctx.session, run)

    assert [%{detail: %{"outcome" => "exited", "exit_status" => 2}}] =
             Nodes.events(kind: :offline_command)
  end

  test "a node that refuses the run is unavailable", ctx do
    task = run_async(ctx)
    {run, _spec} = assigned()

    Session.node_event(ctx.session, "run.refused", %{"run" => run, "reason" => "image_missing"})

    assert {:unavailable, {:node_refused, {:refused, "image_missing", _}}} =
             Task.await(task, 10_000)

    assert Placement.reservations() == []
  end
end
