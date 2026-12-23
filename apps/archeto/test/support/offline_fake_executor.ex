defmodule Archeto.Test.OfflineFakeExecutor do
  @moduledoc """
  Stand-in for `Archeto.Worker.Executor.Node` in the `OfflineCommand.Remote` tests
  (bd-766yji). The dispatcher calls it in the test process, so the script it plays
  and what it saw live in the process dictionary.

  A script is `%{lines: [String.t()], exit: integer() | :hang, marker?: boolean(),
  outcome: map(), prepare: :ok | {:error, term()}}`. The command's start marker is
  taken from the spec's command, as the real script prints it.
  """

  alias Archeto.Nodes.Placement

  @doc "Set the script of the next run."
  @spec script(map()) :: :ok
  def script(script) do
    Process.put({__MODULE__, :script}, script)
    :ok
  end

  @doc "`{node, spec, opts}` of the last `prepare/3`, or nil."
  def prepared, do: Process.get({__MODULE__, :prepared})

  @doc "The handle calls made, oldest first (`:stop`, `:release`)."
  def calls, do: Enum.reverse(Process.get({__MODULE__, :calls}, []))

  @doc "The placement reservations held while the run was open."
  def reserved, do: Process.get({__MODULE__, :reserved})

  def prepare(node, spec, opts) do
    Process.put({__MODULE__, :prepared}, {node, spec, opts})

    case Map.get(current(), :prepare, :ok) do
      :ok -> {:ok, %{handle: {:fake, spec["run"]}, spec: spec}}
      {:error, _} = error -> error
    end
  end

  def open(%{handle: handle, spec: spec}) do
    script = current()
    Process.put({__MODULE__, :reserved}, Placement.reservations())
    ["sh", "-c", _body, marker | _] = spec["command"]

    lines =
      if Map.get(script, :marker?, true),
        do: [marker | Map.get(script, :lines, [])],
        else: Map.get(script, :lines, [])

    for line <- lines, do: send(self(), {handle, {:data, {:eol, line}}})
    if outcome = script[:outcome], do: send(self(), {handle, {:outcome, outcome}})

    case Map.get(script, :exit, 0) do
      :hang -> :ok
      code -> send(self(), {handle, {:exit_status, code}})
    end

    {:ok, handle}
  end

  def stop(_handle), do: log(:stop)
  def release(_handle), do: log(:release)

  defp log(call) do
    Process.put({__MODULE__, :calls}, [call | Process.get({__MODULE__, :calls}, [])])
    :ok
  end

  defp current, do: Process.get({__MODULE__, :script}, %{})
end
