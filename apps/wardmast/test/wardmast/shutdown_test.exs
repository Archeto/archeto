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
         halt_fun: fn -> :ok end,
         stop_fun: fn -> send(test_pid, :stopped) end}
      )

    :ok = Shutdown.begin_drain(pid)
    assert Shutdown.draining?()
    assert {:error, :shutting_down} = Dispatch.dispatch("bd-nonexistent")
    assert {:error, :shutting_down} = Dispatch.resume("bd-nonexistent")
    assert {:error, :shutting_down} = Dispatch.resume_session("bd-nonexistent")
    assert {:error, :shutting_down} = Dispatch.resume_task("bd-nonexistent")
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
         halt_fun: fn -> :ok end,
         stop_fun: fn -> send(test_pid, :stopped) end}
      )

    :ok = Shutdown.begin_drain(pid)
    :ok = Shutdown.begin_drain(pid)
    assert_receive :stopped, 1_000
    refute_receive :stopped, 100
  end

  test "SignalHandler installs via swap_handler and forwards :sigterm" do
    {:ok, mgr} = :gen_event.start_link()
    :ok = :gen_event.add_handler(mgr, :erl_signal_handler, [])

    assert :ok =
             :gen_event.swap_handler(
               mgr,
               {:erl_signal_handler, []},
               {Wardmast.Shutdown.SignalHandler, self()}
             )

    :gen_event.notify(mgr, :sigterm)
    assert_receive :sigterm, 1_000
  end

  test "hard halt fires even after the Shutdown process is stopped" do
    test_pid = self()

    pid =
      start_supervised!(
        {Shutdown,
         name: nil,
         install_handler: false,
         drain_delay_ms: 0,
         grace_ms: 50,
         stop_fun: fn -> :ok end,
         halt_fun: fn -> send(test_pid, :halted) end}
      )

    :ok = Shutdown.begin_drain(pid)
    ref = Process.monitor(pid)
    :ok = stop_supervised(Shutdown)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
    assert_receive :halted, 1_000
  end
end
