defmodule Wardmast.Shutdown do
  @moduledoc """
  Graceful SIGTERM drain (bd-7hfxfx), for running under Kubernetes or systemd.

  On SIGTERM this process:

    1. flips the drain flag at once — `Wardmast.Health.ready/1` (`GET /readyz`)
       answers 503 and `Wardmast.Worker.Dispatch.dispatch/2` / `resume/2` refuse
       with `{:error, :shutting_down}`, so nothing new starts;
    2. waits `drain_delay_ms` (default 5s) so the load balancer sees the 503;
    3. calls `init:stop/0`. Running workers go down through their own shutdown
       path and are left `interrupted`; the next boot's `Workers.Reconciler`
       resumes them (unchanged);
    4. a hard `halt` fires at `grace_ms` (default 25s, under Kubernetes'
       30s `terminationGracePeriodSeconds`) if the orderly stop has not finished.

  Config: `config :wardmast, :shutdown, grace_ms: 25_000, drain_delay_ms: 5_000`
  Raise `terminationGracePeriodSeconds` alongside `grace_ms`.
  """

  use GenServer

  @flag {__MODULE__, :draining}
  @default_grace_ms 25_000
  @default_drain_delay_ms 5_000

  @doc "True once a drain has begun."
  @spec draining?() :: boolean()
  def draining?, do: :persistent_term.get(@flag, false)

  @doc "Flip the flag only (no stop scheduled)."
  @spec mark_draining() :: :ok
  def mark_draining, do: :persistent_term.put(@flag, true)

  @doc "Clear the flag (tests)."
  @spec reset() :: :ok
  def reset do
    _ = :persistent_term.erase(@flag)
    :ok
  end

  @doc "Begin the drain: flips the flag synchronously, then schedules the stop."
  @spec begin_drain(GenServer.server()) :: :ok
  def begin_drain(server \\ __MODULE__) do
    mark_draining()
    GenServer.call(server, :begin_drain)
  end

  @doc false
  @spec hard_halt() :: no_return()
  def hard_halt, do: :erlang.halt(1)

  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @impl true
  def init(opts) do
    cfg = Application.get_env(:wardmast, :shutdown, [])
    get = fn k, d -> Keyword.get(opts, k, Keyword.get(cfg, k, d)) end

    state = %{
      grace_ms: get.(:grace_ms, @default_grace_ms),
      drain_delay_ms: get.(:drain_delay_ms, @default_drain_delay_ms),
      stop_fun: get.(:stop_fun, &:init.stop/0),
      halt_fun: get.(:halt_fun, &__MODULE__.hard_halt/0),
      started?: false
    }

    if Keyword.get(opts, :install_handler, true), do: install_handler(self())
    {:ok, state}
  end

  @impl true
  def handle_call(:begin_drain, _from, %{started?: true} = state), do: {:reply, :ok, state}

  def handle_call(:begin_drain, _from, state) do
    mark_draining()
    Process.send_after(self(), :stop, state.drain_delay_ms)
    schedule_halt(max(state.grace_ms, state.drain_delay_ms), state.halt_fun)
    {:reply, :ok, %{state | started?: true}}
  end

  @impl true
  def handle_info(:sigterm, state) do
    {:reply, :ok, state} = handle_call(:begin_drain, nil, state)
    {:noreply, state}
  end

  def handle_info(:stop, state) do
    state.stop_fun.()
    {:noreply, state}
  end

  def handle_info(_, state), do: {:noreply, state}

  # The hard halt runs in an unlinked process so it survives `init:stop/0`
  # terminating this (supervised) GenServer before a hung sibling finishes.
  defp schedule_halt(ms, halt_fun) do
    _ =
      spawn(fn ->
        Process.sleep(ms)
        halt_fun.()
      end)

    :ok
  end

  # Replace the VM's default SIGTERM handler (which calls init:stop at once)
  # with one that forwards to this process.
  defp install_handler(pid) do
    case :gen_event.swap_handler(
           :erl_signal_server,
           {:erl_signal_handler, []},
           {Wardmast.Shutdown.SignalHandler, pid}
         ) do
      :ok ->
        :ok

      other ->
        require Logger
        Logger.warning("SIGTERM drain handler not installed: #{inspect(other)}")
        :ok
    end
  catch
    _, _ -> :ok
  end
end

defmodule Wardmast.Shutdown.SignalHandler do
  @moduledoc false
  @behaviour :gen_event

  @impl true
  def init({pid, _old}) when is_pid(pid), do: {:ok, pid}
  def init(pid) when is_pid(pid), do: {:ok, pid}

  @impl true
  def handle_event(:sigterm, pid) do
    send(pid, :sigterm)
    {:ok, pid}
  end

  # Everything else keeps the VM's default behaviour.
  def handle_event(signal, pid) do
    :erl_signal_handler.handle_event(signal, [])
    {:ok, pid}
  end

  @impl true
  def handle_call(_, pid), do: {:ok, :ok, pid}
  @impl true
  def handle_info(_, pid), do: {:ok, pid}
end
