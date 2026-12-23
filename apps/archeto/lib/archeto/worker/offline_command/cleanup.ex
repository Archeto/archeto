defmodule Archeto.Worker.OfflineCommand.Cleanup do
  @moduledoc """
  What an offline command leaves behind is removed however its caller ends
  (bd-766yji): a process of its own holds the teardown steps and runs them when
  the run finishes, or when the caller dies first (`:kill` included).
  """

  require Logger

  @doc "Call `fun` with a scope, then run whatever was registered in it, newest first."
  @spec scope((pid() -> result)) :: result when result: var
  def scope(fun) when is_function(fun, 1) do
    caller = self()
    {keeper, ref} = spawn_monitor(fn -> watch(caller) end)

    try do
      fun.(keeper)
    after
      send(keeper, :finish)

      receive do
        {:DOWN, ^ref, :process, ^keeper, _} -> :ok
      end
    end
  end

  @doc "Register `step` under `key`."
  @spec add(pid(), term(), (-> term())) :: :ok
  def add(keeper, key, step) when is_function(step, 0) do
    send(keeper, {:add, key, step})
    :ok
  end

  @doc "Forget the step under `key`: what it would remove is already gone."
  @spec drop(pid(), term()) :: :ok
  def drop(keeper, key) do
    send(keeper, {:drop, key})
    :ok
  end

  defp watch(caller), do: loop(Process.monitor(caller), [])

  defp loop(ref, steps) do
    receive do
      {:add, key, step} -> loop(ref, [{key, step} | steps])
      {:drop, key} -> loop(ref, List.keydelete(steps, key, 0))
      :finish -> run(steps)
      {:DOWN, ^ref, :process, _, _} -> run(steps)
    end
  end

  defp run(steps) do
    Enum.each(steps, fn {key, step} ->
      try do
        step.()
      catch
        kind, reason ->
          Logger.warning("offline command cleanup of #{inspect(key)}: #{inspect({kind, reason})}")
      end
    end)
  end
end
