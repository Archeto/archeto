defmodule Archeto.Leader do
  @moduledoc """
  The single-writer fence for the server (K8S-13, bd-2qfxlc; designs bd-1ox9yn
  §3.2, bd-d13eer §6). In the Postgres flavour `Archeto.SingleInstance`'s pid
  file is useless across pods, so a lease row (`Archeto.Leader.Lease`) says which
  instance is the one writer.

  ## What it does

  A candidate loops: take the lease, start the **leader-only children**
  (migrations, the boot reconcile sweep, the queues, patrols, every timer that
  writes) under a nested supervisor, keep renewing the lease, and on losing it
  stop them. A candidate that does not hold the lease runs none of that and
  `readiness/1` says `{:error, :not_leader}` (`GET /readyz` is 503). The order
  is the point: two instances at once would each run the boot sweep and orphan
  the other's live runs.

  The lifecycle, one phase at a time (`Archeto.Leader.Supervisor` wires it):

    * `:standby` — try `Lease.acquire/4` every `:retry_ms`.
    * `:starting` — lease held; the children are being started by a separate
      process, so renewing never waits on a migration.
    * `:leading` — children up; renew every `:renew_ms`.
    * `:stopping` — lease lost (or its local deadline passed); children being
      stopped. No new attempt until they are down.

  ## Losing the lease

  A renewal the database refuses (another holder, or the lease expired) steps
  down at once. A renewal that cannot reach the database steps down once
  `:ttl_ms` has passed since the last successful one, measured on the
  monotonic clock from before the request was sent — so a partitioned leader
  stops itself no later than the moment the lease can be taken over. `leader?/1`
  reads that deadline too (ETS, no call into this process), so a gate such as
  `Archeto.SingleInstance.primary?/0` turns false the instant it passes.

  A children start that is already in flight when the lease is lost finishes
  (a running migration is not interrupted) and is stopped straight after.
  Writers that need a hard guarantee compare the **fencing token**
  (`fencing_token/1`, `Archeto.Leader.Lease.valid?/4`): it rises on every change
  of holder.

  ## Failure

  A children start that fails (a migration raising) crashes this process with
  `{:leader_boot_failed, reason}`: it frees the lease and the supervisor
  restarts it, which retries and, past its restart intensity, takes the
  application down — the loud boot failure the flat tree always had. Children
  that die for good (their supervisor's intensity) do the same.

  ## Options

  `:name` (also the ETS table and the base of the children supervisor's name),
  `:lease` (row name, `"server"`), `:holder` (unique per boot), `:ttl_ms`,
  `:renew_ms`, `:retry_ms`, `:children` (the leader-only child specs), `:notify`
  (a pid sent `{:leader, name, event}` / `{:leader, name, :acquired, token}`,
  for tests). Defaults come from `config :archeto, Archeto.Leader`.
  """

  use GenServer

  alias Archeto.Leader.Lease

  require Logger

  @default_ttl_ms 30_000
  @default_renew_ms 10_000
  @default_retry_ms 5_000
  @db_timeout_cap_ms 5_000

  # ---- public API -------------------------------------------------------------

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "The pid of the leader process `name`, or `nil`."
  @spec whereis(atom()) :: pid() | nil
  def whereis(name \\ __MODULE__), do: Process.whereis(name)

  @doc "The name of the `DynamicSupervisor` that holds `name`'s leader-only children."
  @spec children_supervisor(atom()) :: atom()
  # `name` is the leader's own registered name: a module atom in the
  # application tree (or a fixed atom in tests), never request input, and one
  # atom is derived per leader.
  # sobelow_skip ["DOS.BinToAtom"]
  def children_supervisor(name \\ __MODULE__), do: :"#{name}.Children"

  @doc "Child spec of `children_supervisor/1`."
  @spec children_spec(atom()) :: Supervisor.child_spec()
  def children_spec(name \\ __MODULE__) do
    %{
      id: children_supervisor(name),
      start:
        {DynamicSupervisor, :start_link,
         [[strategy: :one_for_one, max_children: 1, name: children_supervisor(name)]]},
      type: :supervisor,
      shutdown: :infinity
    }
  end

  @doc """
  Whether this instance holds the lease right now: held, and its local deadline
  not passed. Reads ETS, never calls the process, so it answers while a renewal
  is blocked on the database; `false` when no leader runs.
  """
  @spec leader?(atom()) :: boolean()
  def leader?(name \\ __MODULE__) do
    case lookup(name) do
      {_token, valid_until} -> now() < valid_until
      nil -> false
    end
  end

  @doc "The fencing token of the lease this instance holds, or `nil`."
  @spec fencing_token(atom()) :: pos_integer() | nil
  def fencing_token(name \\ __MODULE__) do
    case lookup(name) do
      {token, valid_until} -> if now() < valid_until, do: token
      nil -> nil
    end
  end

  @doc """
  Readiness for `Archeto.Health`: `:ok`, or `{:error, :not_leader}` while this
  instance does not hold the lease. `:ok` when no leader runs at all (the SQLite
  flavour, the test environment), where the guard is not this one.
  """
  @spec readiness(atom()) :: :ok | {:error, :not_leader}
  def readiness(name \\ __MODULE__) do
    cond do
      :ets.whereis(name) == :undefined -> :ok
      leader?(name) -> :ok
      true -> {:error, :not_leader}
    end
  end

  @doc "A holder identity unique to this boot: `<hostname>-<random>` (the pod name on Kubernetes)."
  @spec default_holder() :: String.t()
  def default_holder do
    {:ok, host} = :inet.gethostname()
    "#{host}-#{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}"
  end

  # ---- GenServer --------------------------------------------------------------

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    cfg = Application.get_env(:archeto, __MODULE__, [])
    get = fn key, default -> Keyword.get(opts, key, Keyword.get(cfg, key, default)) end
    name = Keyword.get(opts, :name, __MODULE__)

    :ets.new(name, [:named_table, :protected, read_concurrency: true])

    state = %{
      name: name,
      lease: get.(:lease, "server"),
      holder: get.(:holder, nil) || default_holder(),
      ttl_ms: get.(:ttl_ms, @default_ttl_ms),
      renew_ms: get.(:renew_ms, @default_renew_ms),
      retry_ms: get.(:retry_ms, @default_retry_ms),
      children: Keyword.get(opts, :children, []),
      notify: Keyword.get(opts, :notify),
      phase: :standby,
      table_ready?: false,
      token: nil,
      valid_until: nil,
      starter: nil,
      subtree: nil,
      stop_after_start?: false
    }

    {:ok, state, {:continue, :first_attempt}}
  end

  @impl true
  def handle_continue(:first_attempt, state), do: {:noreply, attempt(state)}

  @impl true
  def handle_info(:tick, state), do: {:noreply, attempt(state)}

  # The starter process finished: the subtree is up, or the boot failed.
  def handle_info({:starter_done, ref, result}, %{starter: {ref, mon}} = state) do
    Process.demonitor(mon, [:flush])
    state = %{state | starter: nil}

    case result do
      {:ok, pid} ->
        mon = Process.monitor(pid)

        if state.stop_after_start? do
          emit(state, :children_started)
          {:noreply, begin_stop(%{state | subtree: {pid, mon}, stop_after_start?: false})}
        else
          emit(state, :children_started)
          {:noreply, %{state | phase: :leading, subtree: {pid, mon}}}
        end

      {:error, reason} ->
        {:stop, {:leader_boot_failed, reason}, state}
    end
  end

  def handle_info({:DOWN, mon, :process, _pid, reason}, %{starter: {_ref, mon}} = state) do
    {:stop, {:leader_boot_failed, {:starter_down, reason}}, state}
  end

  # The children supervisor went down by itself (its restart intensity, a crash).
  def handle_info({:DOWN, mon, :process, _pid, reason}, %{subtree: {_pid2, mon}} = state) do
    {:stop, {:shutdown, {:leader_children_down, reason}}, %{state | subtree: nil}}
  end

  # The planned stop finished.
  def handle_info({:stopped, ref}, %{phase: {:stopping, ref}} = state) do
    emit(state, :children_stopped)
    send(self(), :tick)
    {:noreply, %{state | phase: :standby, subtree: nil}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    publish(state, nil)

    # Free the lease only when the children are really down (the shutdown order
    # stops them first); otherwise let it run out, so no successor starts while
    # a deposed leader's children still write.
    with token when not is_nil(token) <- state.token,
         true <- children_down?(state) do
      try do
        Lease.release(state.lease, state.holder, token, timeout: @db_timeout_cap_ms)
      catch
        _, _ -> :ok
      end
    end

    :ok
  end

  # ---- phases -----------------------------------------------------------------

  # standby: bring the lease table up and try to take the lease.
  defp attempt(%{phase: :standby} = state) do
    t0 = now()

    case try_acquire(state) do
      {:ok, token, state} ->
        Logger.info(
          "Leader: acquired lease #{state.lease} (holder #{state.holder}, fencing token #{token})"
        )

        state = %{state | token: token, valid_until: t0 + state.ttl_ms}
        publish(state, state)
        emit(state, :acquired, token)
        schedule(state.renew_ms)
        start_children(%{state | phase: :starting})

      {:held, state} ->
        emit(state, :held)
        schedule(state.retry_ms)
        state

      {:error, state} ->
        schedule(state.retry_ms)
        state
    end
  end

  # starting / leading: renew.
  defp attempt(%{phase: phase} = state) when phase in [:starting, :leading] do
    t0 = now()

    case renew(state) do
      :ok ->
        state = %{state | valid_until: t0 + state.ttl_ms}
        publish(state, state)
        schedule(state.renew_ms)
        state

      :lost ->
        Logger.warning("Leader: lease #{state.lease} lost (taken over or expired); stepping down")
        step_down(state)

      :error ->
        if now() >= state.valid_until do
          Logger.warning(
            "Leader: lease #{state.lease} not renewed within #{state.ttl_ms}ms; stepping down"
          )

          step_down(state)
        else
          schedule(min(state.renew_ms, state.retry_ms))
          state
        end
    end
  end

  # stopping: the stop's completion restarts the loop.
  defp attempt(state), do: state

  defp step_down(state) do
    publish(state, nil)
    emit(state, :lost)

    case state.phase do
      :starting ->
        # The start is in flight and cannot be interrupted; stop it when it lands.
        %{state | stop_after_start?: true}

      :leading ->
        begin_stop(state)
    end
  end

  defp begin_stop(%{subtree: {pid, mon}} = state) do
    Process.demonitor(mon, [:flush])
    parent = self()
    ref = make_ref()
    sup = children_supervisor(state.name)

    spawn_link(fn ->
      _ = safe_terminate(sup, pid)
      send(parent, {:stopped, ref})
    end)

    %{state | phase: {:stopping, ref}, token: nil, valid_until: nil}
  end

  defp safe_terminate(sup, pid) do
    DynamicSupervisor.terminate_child(sup, pid)
  catch
    :exit, _ -> :ok
  end

  defp start_children(state) do
    parent = self()
    ref = make_ref()
    sup = children_supervisor(state.name)
    children = state.children

    {_pid, mon} =
      spawn_monitor(fn ->
        send(parent, {:starter_done, ref, start_subtree(sup, children)})
      end)

    %{state | starter: {ref, mon}}
  end

  defp start_subtree(sup, children) do
    wait_for(sup)

    spec = %{
      id: :leader_children,
      start: {Supervisor, :start_link, [children, [strategy: :one_for_one]]},
      type: :supervisor,
      restart: :temporary,
      shutdown: :infinity
    }

    case DynamicSupervisor.start_child(sup, spec) do
      {:ok, pid} -> {:ok, pid}
      {:error, reason} -> {:error, reason}
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  # The children supervisor is the next child after this process in its
  # supervisor; the first lease round-trip normally outlasts that.
  defp wait_for(sup, tries \\ 100) do
    cond do
      Process.whereis(sup) != nil ->
        :ok

      tries == 0 ->
        :ok

      true ->
        receive do
        after
          50 -> wait_for(sup, tries - 1)
        end
    end
  end

  # ---- lease I/O --------------------------------------------------------------

  defp try_acquire(state) do
    with {:ok, state} <- ensure_table(state) do
      case Lease.acquire(state.lease, state.holder, state.ttl_ms, timeout: db_timeout(state)) do
        {:ok, token} -> {:ok, token, state}
        :held -> {:held, state}
      end
    end
  catch
    kind, reason -> failed("acquire", kind, reason, state)
  end

  defp ensure_table(%{table_ready?: true} = state), do: {:ok, state}

  defp ensure_table(state) do
    case Lease.ensure_table() do
      :ok ->
        {:ok, %{state | table_ready?: true}}

      {:error, e} ->
        failed("create the lease table", :error, e, state)
    end
  end

  defp renew(state) do
    Lease.renew(state.lease, state.holder, state.token, state.ttl_ms, timeout: db_timeout(state))
  catch
    kind, reason ->
      _ = failed("renew", kind, reason, state)
      :error
  end

  defp failed(what, kind, reason, state) do
    Logger.warning("Leader: could not #{what} lease #{state.lease}: #{inspect({kind, reason})}")
    {:error, state}
  end

  defp db_timeout(state), do: min(state.ttl_ms, @db_timeout_cap_ms)

  defp children_down?(%{subtree: {pid, _}}), do: not Process.alive?(pid)
  defp children_down?(%{starter: {_, _}}), do: false
  defp children_down?(%{phase: {:stopping, _}}), do: false
  defp children_down?(_state), do: true

  # ---- helpers ----------------------------------------------------------------

  defp schedule(ms), do: Process.send_after(self(), :tick, ms)

  defp now, do: System.monotonic_time(:millisecond)

  defp lookup(name) do
    case :ets.lookup(name, :lease) do
      [{:lease, token, valid_until}] -> {token, valid_until}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp publish(%{name: name}, nil), do: :ets.delete(name, :lease)

  defp publish(%{name: name}, %{token: token, valid_until: valid_until}),
    do: :ets.insert(name, {:lease, token, valid_until})

  defp emit(state, event), do: notify(state, {:leader, state.name, event})
  defp emit(state, event, arg), do: notify(state, {:leader, state.name, event, arg})

  defp notify(%{notify: pid}, msg) when is_pid(pid), do: send(pid, msg)
  defp notify(_state, _msg), do: :ok
end
