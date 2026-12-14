defmodule Wardmast.HealthTest do
  use Wardmast.DataCase, async: false

  alias Wardmast.Health
  alias Wardmast.Shutdown

  setup do
    Shutdown.reset()
    on_exit(&Shutdown.reset/0)
  end

  test "ready when repo answers and required processes run" do
    assert :ok = Health.ready(required: [Wardmast.PubSub])
  end

  test "not ready when a required process is missing" do
    assert {:error, :supervisors} = Health.ready(required: [Wardmast.DoesNotExist])
  end

  test "not ready when the repo check fails" do
    assert {:error, :database} =
             Health.ready(required: [], repo_check: fn -> {:error, :boom} end)
  end

  test "not ready while draining" do
    Shutdown.mark_draining()
    assert {:error, :draining} = Health.ready(required: [])
  end
end
