defmodule Archeto.HealthTest do
  use Archeto.DataCase, async: false

  alias Archeto.Health
  alias Archeto.Shutdown

  setup do
    Shutdown.reset()
    on_exit(&Shutdown.reset/0)
  end

  test "ready when repo answers and required processes run" do
    assert :ok = Health.ready(required: [Archeto.PubSub])
  end

  test "not ready when a required process is missing" do
    assert {:error, :supervisors} = Health.ready(required: [Archeto.DoesNotExist])
  end

  test "not ready when the repo check fails" do
    assert {:error, :database} =
             Health.ready(required: [], repo_check: fn -> {:error, :boom} end)
  end

  test "not ready while draining" do
    Shutdown.mark_draining()
    assert {:error, :draining} = Health.ready(required: [])
  end

  # K8S-13: a candidate that has not taken the leader lease is not ready.
  test "not ready while this instance does not hold the leader lease" do
    assert {:error, :not_leader} =
             Health.ready(required: [], leader_check: fn -> {:error, :not_leader} end)

    assert :ok = Health.ready(required: [], leader_check: fn -> :ok end)
  end

  test "the leader check comes before the database check" do
    assert {:error, :not_leader} =
             Health.ready(
               required: [],
               repo_check: fn -> {:error, :boom} end,
               leader_check: fn -> {:error, :not_leader} end
             )
  end
end
