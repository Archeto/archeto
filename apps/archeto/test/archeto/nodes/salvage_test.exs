defmodule Archeto.Nodes.SalvageTest do
  @moduledoc """
  bd-zeyh6x: a cluster node's snapshotter uploads for a run its restarted session does not
  know; `Nodes.Salvage.context/3` is what lets the primary take them.
  """
  use Archeto.DataCase, async: false

  alias Archeto.Nodes
  alias Archeto.Nodes.{Registry, Salvage, Session}
  alias Archeto.Workers.Run

  @version "1.2.3"

  setup do
    prev = Application.fetch_env(:archeto, :node_primary_version)
    Application.put_env(:archeto, :node_primary_version, @version)

    on_exit(fn ->
      case prev do
        {:ok, v} -> Application.put_env(:archeto, :node_primary_version, v)
        :error -> Application.delete_env(:archeto, :node_primary_version)
      end

      for {pid, _} <- Registry.list(),
          do: Archeto.ProcessTeardown.stop_child(Archeto.Nodes.SessionSupervisor, pid)
    end)

    :ok
  end

  defp enroll!(name) do
    {:ok, %{token: token}} = Nodes.mint_join_token([name: name], "operator:test")
    {:ok, %{node: node}} = Nodes.redeem_join_token(token)
    node
  end

  defp attach!(node, backend) do
    {:ok, %{pid: pid}} =
      Registry.attach(
        node,
        self(),
        %{
          "agent_version" => @version,
          "proto" => 1,
          "caps" => %{"backend" => backend},
          "capacity" => %{"suggestion" => 4},
          "inventory" => %{"runs" => [], "retained" => []}
        },
        tick_ms: :infinity
      )

    pid
  end

  defp run!(node, state) do
    Ash.create!(Run, %{
      task_id: "bd-salv-#{System.unique_integer([:positive])}",
      base_task_id: "bd-salv",
      repo: "trib/repo",
      kind: :implement,
      provider: "claude",
      state: state,
      node_id: node && node.id,
      started_at: DateTime.utc_now()
    })
  end

  defp ctx_fun(_run), do: {:ok, %{home: "/h", branch: "b", base: "main", seeded_paths: []}}
  defp opts, do: [context_fun: &ctx_fun/1]

  test "a live run on this cluster node, unknown to the session, is accepted" do
    node = enroll!("k1")
    pid = attach!(node, "k8s")
    run = run!(node, :working)

    # the session itself still refuses: nothing holds the run
    assert :error = Session.checkout_context(pid, run.id)
    assert {:ok, %{home: "/h", branch: "b"}} = Salvage.context(pid, run.id, opts())
  end

  test "a review run's context is read-only; an implement run's is not" do
    node = enroll!("k1r")
    pid = attach!(node, "k8s")

    review =
      Ash.create!(Run, %{
        task_id: "bd-salv-rv#review",
        base_task_id: "bd-salv-rv",
        repo: "trib/repo",
        kind: :review,
        provider: "claude",
        state: :working,
        node_id: node.id,
        started_at: DateTime.utc_now()
      })

    assert {:ok, %{read_only?: true}} = Salvage.context(pid, review.id, opts())
    {:ok, impl_ctx} = Salvage.context(pid, run!(node, :working).id, opts())
    refute Map.get(impl_ctx, :read_only?)
  end

  test "a quiesced-and-waiting state (:waiting) is live too" do
    node = enroll!("k2")
    pid = attach!(node, "k8s")
    assert {:ok, _} = Salvage.context(pid, run!(node, :waiting).id, opts())
  end

  test "a finished run is refused" do
    node = enroll!("k3")
    pid = attach!(node, "k8s")
    assert :error = Salvage.context(pid, run!(node, :finished).id, opts())
  end

  test "a run on another node is refused" do
    node = enroll!("k4")
    other = enroll!("k5")
    pid = attach!(node, "k8s")
    _other_pid = attach!(other, "k8s")
    assert :error = Salvage.context(pid, run!(other, :working).id, opts())
  end

  test "a run with no node, or no row, is refused" do
    node = enroll!("k6")
    pid = attach!(node, "k8s")
    assert :error = Salvage.context(pid, run!(nil, :working).id, opts())
    assert :error = Salvage.context(pid, "no-such-run", opts())
  end

  test "a machine node is not salvaged: its recovery path owns the upload" do
    node = enroll!("m1")
    pid = attach!(node, "podman")
    assert :error = Salvage.context(pid, run!(node, :working).id, opts())
  end

  test "no home clone to take the work into is a refusal" do
    node = enroll!("k7")
    pid = attach!(node, "k8s")
    run = run!(node, :working)

    assert :error =
             Salvage.context(pid, run.id, context_fun: fn _ -> {:error, :no_home_clone} end)
  end

  describe "context_for_node/3: no session (bd-19pjjy)" do
    defp enroll_cluster!(name) do
      {:ok, %{token: token}} =
        Nodes.mint_join_token([name: name, kind: "cluster"], "operator:test")

      {:ok, %{node: node}} = Nodes.redeem_join_token(token, %{kind: "cluster"})
      Nodes.get_node(node.id)
    end

    test "a live run on a cluster node with no session is accepted" do
      node = enroll_cluster!("c1")
      assert Registry.lookup(node.id) == nil

      assert {:ok, %{home: "/h"}} =
               Salvage.context_for_node(node, run!(node, :working).id, opts())
    end

    test "a review run is read-only" do
      node = enroll_cluster!("c2")

      review =
        Ash.create!(Run, %{
          task_id: "bd-salv-r#review",
          base_task_id: "bd-salv-r",
          repo: "trib/repo",
          kind: :review,
          provider: "claude",
          state: :working,
          node_id: node.id,
          started_at: DateTime.utc_now()
        })

      assert {:ok, %{read_only?: true}} = Salvage.context_for_node(node, review.id, opts())
    end

    test "a finished run, another node's run, a run with no node and no row are refused" do
      node = enroll_cluster!("c3")
      other = enroll_cluster!("c4")

      assert :error = Salvage.context_for_node(node, run!(node, :finished).id, opts())
      assert :error = Salvage.context_for_node(node, run!(other, :working).id, opts())
      assert :error = Salvage.context_for_node(node, run!(nil, :working).id, opts())
      assert :error = Salvage.context_for_node(node, "no-such-run", opts())
    end

    test "a machine node, or no node, is refused" do
      machine = enroll!("m2")
      machine = Nodes.get_node(machine.id)
      assert :error = Salvage.context_for_node(machine, run!(machine, :working).id, opts())
      assert :error = Salvage.context_for_node(nil, "x", opts())
    end

    test "no home clone is a refusal" do
      node = enroll_cluster!("c5")
      run = run!(node, :working)

      assert :error =
               Salvage.context_for_node(node, run.id,
                 context_fun: fn _ -> {:error, :no_home_clone} end
               )
    end
  end
end
