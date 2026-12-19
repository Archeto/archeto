defmodule Archeto.Nodes.PodModeCapacityTest do
  @moduledoc """
  K8S-14 (bd-7n30mb): in pod mode the pod is not a worker host. Placement defaults to
  `remote_only`, the pod's own cap defaults to 0, and a run that is not
  placement-eligible is held, never run on the pod.
  """
  use Archeto.DataCase, async: false

  alias Archeto.Nodes.LocalCapacity
  alias Archeto.Nodes.Placement
  alias Archeto.PodMode
  alias Archeto.Settings

  @eligible %{
    task_id: "bd-podmode1",
    workspace_id: "ws-1",
    kind: :implementer,
    provider: :claude,
    layout: :private_clone,
    no_pr?: false,
    mode: :remote_only
  }

  setup do
    prior = Application.get_env(:archeto, PodMode)
    prior_hw = Application.fetch_env(:archeto, :local_hardware)
    Application.put_env(:archeto, :local_hardware, %{cpus: 8, mem_total: 64 * 1024 * 1024 * 1024})

    on_exit(fn ->
      if prior,
        do: Application.put_env(:archeto, PodMode, prior),
        else: Application.delete_env(:archeto, PodMode)

      Settings.set_nodes_local_max_workers(nil)
      LocalCapacity.release(@eligible.task_id)

      case prior_hw do
        {:ok, v} -> Application.put_env(:archeto, :local_hardware, v)
        :error -> Application.delete_env(:archeto, :local_hardware)
      end
    end)

    :ok
  end

  defp pod_mode(on?), do: Application.put_env(:archeto, PodMode, enabled: on?)

  describe "placement default" do
    test "a workspace that sets nothing is local_only without pod mode and remote_only with it" do
      pod_mode(false)
      assert Placement.mode(%{config: %{}}) == :local_only
      assert Placement.mode(nil) == :local_only

      pod_mode(true)
      assert Placement.mode(%{config: %{}}) == :remote_only
      assert Placement.mode(%{config: %{"worker" => %{}}}) == :remote_only
      assert Placement.mode(nil) == :remote_only
    end

    test "an explicit worker.placement still wins in pod mode" do
      pod_mode(true)

      for mode <- ~w(local_only prefer_remote prefer_local remote_only) do
        assert Placement.mode(%{config: %{"worker" => %{"placement" => mode}}}) ==
                 String.to_existing_atom(mode)
      end
    end

    test "a malformed value stays local_only: a typo does not widen where runs go" do
      pod_mode(true)
      assert Placement.mode(%{config: %{"worker" => %{"placement" => "nonsense"}}}) == :local_only
    end
  end

  describe "the pod's own cap" do
    test "defaults to the hardware suggestion without pod mode" do
      pod_mode(false)
      assert %{cap: cap, source: :suggestion} = LocalCapacity.cap()
      assert cap > 0
    end

    test "defaults to 0 in pod mode" do
      pod_mode(true)
      assert %{cap: 0, source: :pod_mode, offered: 0} = LocalCapacity.cap()
    end

    test "an explicit nodes.local_max_workers still wins in pod mode" do
      pod_mode(true)
      {:ok, _} = Settings.set_nodes_local_max_workers(3)
      assert %{cap: 3, source: :override} = LocalCapacity.cap()
    end
  end

  describe "ineligible runs are held, not run on the pod" do
    test "a run that is not in a podman container is held at cap 0" do
      pod_mode(true)
      request = %{@eligible | layout: :bwrap_worktree}

      assert {:error, {:no_node_capacity, info}} =
               LocalCapacity.gate_with_reason(request, nodes: [], remote_available?: true)

      assert info.cap == 0
      assert info.message =~ "pod mode"
    end

    test "a local_only workspace is held too" do
      pod_mode(true)
      request = %{@eligible | mode: :local_only}

      assert {:error, {:no_node_capacity, _}} =
               LocalCapacity.gate_with_reason(request, nodes: [], remote_available?: true)
    end

    test "--over-cap does not put a run on the pod" do
      pod_mode(true)
      request = %{@eligible | layout: :bwrap_worktree}

      assert {:error, {:no_node_capacity, _}} =
               LocalCapacity.gate_with_reason(request,
                 nodes: [],
                 remote_available?: true,
                 force: true
               )

      assert {:error, {:no_node_capacity, _}} =
               LocalCapacity.admit("bd-podmode1", :implementer, force: true)
    end

    test "without pod mode the same run is admitted locally, as before" do
      pod_mode(false)
      request = %{@eligible | layout: :bwrap_worktree, mode: :local_only}

      assert {:ok, :local, {:local_only, _}} =
               LocalCapacity.gate_with_reason(request, nodes: [], remote_available?: true)
    end

    test "an operator override above 0 lets a local-only run start on the pod" do
      pod_mode(true)
      {:ok, _} = Settings.set_nodes_local_max_workers(2)
      request = %{@eligible | layout: :bwrap_worktree}

      assert {:ok, :local, _} =
               LocalCapacity.gate_with_reason(request, nodes: [], remote_available?: true)
    end
  end
end
