defmodule Archeto.MCP.WorkerStopTest do
  @moduledoc """
  bd-z516ip: `worker_stop` accepts the ReviewGate synthetic ids (`<base>#review`,
  `<base>#review#impl1`, …) that `arb worker stop` and `POST /api/workers/:task_id/stop`
  accept, authorized as the base ticket.
  """
  use Archeto.DataCase, async: false

  alias Archeto.MCP.Scope
  alias Archeto.MCP.Tools
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.Workspace
  alias Archeto.Worker

  setup do
    ws = workspace!("zstopa")
    other = workspace!("zstopb")
    base = Ash.create!(Issue, %{title: "t", workspace_id: ws.id}).id

    %{ws: ws, other: other, base: base, coordinator: %Scope{tier: :coordinator}}
  end

  defp workspace!(prefix) do
    n = System.unique_integer([:positive])
    Ash.create!(Workspace, %{name: "#{prefix}-#{n}", prefix: "#{prefix}#{n}"})
  end

  defp worker!(task_id, ws) do
    {:ok, pid} = Worker.start(task_id: task_id, repo: "arbiter", workspace_id: ws.id)
    on_exit(fn -> Archeto.Test.ProcessCleanup.stop(pid, :normal) end)
    pid
  end

  for suffix <- ["#review", "#review#impl1"] do
    test "stops the worker under <base>#{suffix}", %{coordinator: c, ws: ws, base: base} do
      id = base <> unquote(suffix)
      pid = worker!(id, ws)
      ref = Process.monitor(pid)

      assert {:ok, %{task_id: ^id, stopped: true}} = Tools.worker_stop(c, %{"task_id" => id})
      assert_receive {:DOWN, ^ref, :process, ^pid, _}
    end
  end

  test "a synthetic id of a ticket in another workspace is not found, and keeps running",
       %{ws: ws, other: other, base: base} do
    id = base <> "#review#impl1"
    pid = worker!(id, ws)
    scoped = %Scope{tier: :coordinator, workspace_id: other.id}

    assert {:error, {:not_found, _}} = Tools.worker_stop(scoped, %{"task_id" => id})
    assert Worker.whereis(id) == pid
  end

  test "a synthetic id with no worker says so", %{coordinator: c, base: base} do
    id = base <> "#review#impl1"

    assert {:error, {:not_found, message}} = Tools.worker_stop(c, %{"task_id" => id})
    assert message == "no running worker for task #{id}"
  end
end
