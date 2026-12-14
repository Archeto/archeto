defmodule Wardmast.ShutdownTest do
  use Wardmast.DataCase, async: false

  alias Wardmast.Shutdown
  alias Wardmast.Worker.Dispatch

  setup do
    Shutdown.reset()
    on_exit(&Shutdown.reset/0)
  end

  test "not draining by default" do
    refute Shutdown.draining?()
  end

  test "begin_drain flips draining and refuses new dispatches and resumes" do
    test_pid = self()

    pid =
      start_supervised!(
        {Shutdown,
         name: nil,
         install_handler: false,
         drain_delay_ms: 0,
         stop_fun: fn -> send(test_pid, :stopped) end}
      )

    :ok = Shutdown.begin_drain(pid)
    assert Shutdown.draining?()
    assert {:error, :shutting_down} = Dispatch.dispatch("bd-nonexistent")
    assert {:error, :shutting_down} = Dispatch.resume("bd-nonexistent")
    assert_receive :stopped, 1_000
  end

  test "begin_drain is idempotent" do
    test_pid = self()

    pid =
      start_supervised!(
        {Shutdown,
         name: nil,
         install_handler: false,
         drain_delay_ms: 0,
         stop_fun: fn -> send(test_pid, :stopped) end}
      )

    :ok = Shutdown.begin_drain(pid)
    :ok = Shutdown.begin_drain(pid)
    assert_receive :stopped, 1_000
    refute_receive :stopped, 100
  end
end
