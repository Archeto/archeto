defmodule Archeto.Worker.RunLogStore.Flusher do
  @moduledoc """
  Ships live runs' transcripts to the object store every
  `Archeto.Worker.RunLogStore.flush_interval_ms/0` (K8S-10, bd-6847w4).

  `Archeto.Worker.OutputLog.open/1` registers a run (when the store is on);
  `Archeto.Worker.RunLogStore.finalize/1` unregisters it. On each tick every
  registered run gets `RunLogStore.flush_segment/2` plus a prompt sync when the
  prompt file changed. A failed flush leaves the offset where it was, so the
  next tick retries the same slice.

  Each registration monitors the registering process (the worker). If it dies
  without finalising, one last flush runs and the run is dropped, so a crashing
  worker loses nothing that was already on disk.

  Options: `:name` (default this module), `:interval_ms`, `:notify` (a pid that
  receives `{:run_log_flushed, run_id, key}` per shipped segment — a test seam).
  """

  use GenServer

  require Logger

  alias Archeto.Worker.RunLogStore

  @flush_timeout 120_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Start shipping `run_id`'s transcript. `:ok` also when no Flusher is running."
  @spec register(String.t(), GenServer.server()) :: :ok
  def register(run_id, server \\ __MODULE__), do: call(server, {:register, run_id, self()})

  @doc "Stop shipping `run_id` (it is being finalised)."
  @spec unregister(String.t(), GenServer.server()) :: :ok
  def unregister(run_id, server \\ __MODULE__), do: call(server, {:unregister, run_id})

  @doc "Run one flush pass over every registered run, now. Returns when done."
  @spec flush_all(GenServer.server()) :: :ok
  def flush_all(server \\ __MODULE__), do: call(server, :flush_all)

  defp call(server, msg) do
    GenServer.call(server, msg, :infinity)
  catch
    :exit, {:noproc, _} -> :ok
  end

  @impl true
  def init(opts) do
    state = %{
      runs: %{},
      interval_ms: Keyword.get_lazy(opts, :interval_ms, &RunLogStore.flush_interval_ms/0),
      notify: Keyword.get(opts, :notify)
    }

    Process.send_after(self(), :tick, state.interval_ms)
    {:ok, state}
  end

  @impl true
  def handle_call({:register, run_id, pid}, _from, state) do
    runs =
      Map.put_new_lazy(state.runs, run_id, fn ->
        %{offset: nil, ref: Process.monitor(pid), prompt_sig: nil}
      end)

    {:reply, :ok, %{state | runs: runs}}
  end

  def handle_call({:unregister, run_id}, _from, state) do
    case Map.pop(state.runs, run_id) do
      {nil, _} ->
        {:reply, :ok, state}

      {%{ref: ref}, runs} ->
        Process.demonitor(ref, [:flush])
        {:reply, :ok, %{state | runs: runs}}
    end
  end

  def handle_call(:flush_all, _from, state),
    do: {:reply, :ok, flush_runs(state, Map.keys(state.runs))}

  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, state.interval_ms)
    {:noreply, flush_runs(state, Map.keys(state.runs))}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Enum.find(state.runs, fn {_id, run} -> run.ref == ref end) do
      nil ->
        {:noreply, state}

      {run_id, _run} ->
        state = flush_runs(state, [run_id])
        {:noreply, %{state | runs: Map.delete(state.runs, run_id)}}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp flush_runs(state, []), do: state

  defp flush_runs(state, run_ids) do
    results =
      run_ids
      |> Task.async_stream(&{&1, flush_run(&1, Map.fetch!(state.runs, &1), state.notify)},
        max_concurrency: 4,
        timeout: @flush_timeout,
        on_timeout: :kill_task,
        ordered: false
      )
      |> Enum.flat_map(fn
        {:ok, {run_id, run}} -> [{run_id, run}]
        {:exit, _} -> []
      end)

    runs = Enum.reduce(results, state.runs, fn {id, run}, acc -> Map.put(acc, id, run) end)
    %{state | runs: runs}
  end

  defp flush_run(run_id, run, notify) do
    run
    |> ensure_offset(run_id)
    |> flush_transcript(run_id, notify)
    |> flush_prompt(run_id)
  rescue
    e ->
      Logger.warning("RunLogStore.Flusher #{run_id}: #{Exception.message(e)}")
      run
  end

  defp ensure_offset(%{offset: nil} = run, run_id) do
    case RunLogStore.store_offset(run_id) do
      {:ok, offset} -> %{run | offset: offset}
      {:error, reason} -> warn(run_id, :store_offset, reason, run)
    end
  end

  defp ensure_offset(run, _run_id), do: run

  defp flush_transcript(%{offset: nil} = run, _run_id, _notify), do: run

  defp flush_transcript(%{offset: offset} = run, run_id, notify) do
    case RunLogStore.flush_segment(run_id, offset) do
      {:ok, new_offset, key} ->
        if key && notify, do: send(notify, {:run_log_flushed, run_id, key})
        %{run | offset: new_offset}

      {:error, reason} ->
        warn(run_id, :flush_segment, reason, run)
    end
  end

  defp flush_prompt(run, run_id) do
    sig =
      case File.stat(Archeto.Worker.PromptLog.path_for(run_id)) do
        {:ok, %File.Stat{size: size, mtime: mtime}} -> {size, mtime}
        _ -> nil
      end

    cond do
      sig == nil or sig == run.prompt_sig ->
        run

      RunLogStore.sync_prompt(run_id) == :ok ->
        %{run | prompt_sig: sig}

      true ->
        run
    end
  end

  defp warn(run_id, step, reason, run) do
    Logger.warning("RunLogStore.Flusher #{run_id} #{step}: #{inspect(reason)}")
    run
  end
end
