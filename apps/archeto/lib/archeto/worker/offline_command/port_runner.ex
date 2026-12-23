defmodule Archeto.Worker.OfflineCommand.PortRunner do
  @moduledoc """
  Run a sandbox's argv to completion (bd-766yji): bounded output, a deadline past
  which the process tree is killed, and the sandbox's start marker.
  """

  alias Archeto.Worker.OfflineCommand.Cleanup
  alias Archeto.Worker.OsProcess
  alias Archeto.Worker.ReleaseEnv

  @max_output 262_144

  @type run :: %{
          exit_status: non_neg_integer(),
          output: String.t(),
          started?: boolean(),
          deadline?: boolean()
        }

  @doc false
  # The server's PATH without a release's own bin dirs (bd-2oelme), for the
  # sandbox client and the command inside it.
  @spec server_path() :: String.t()
  def server_path do
    cleaned = for {"PATH", path} when is_binary(path) <- ReleaseEnv.port_env([]), do: path
    List.first(cleaned) || System.get_env("PATH") || "/usr/bin:/bin"
  end

  @doc "How many bytes of output are kept (the tail)."
  @spec max_output() :: pos_integer()
  def max_output, do: @max_output

  @doc """
  Run `argv`. Options: `:token` (the marker the sandboxed script prints first;
  required), `:deadline_ms` (required), `:scope` (a `Cleanup` scope; required),
  `:env` (the client's whole environment, `[{name, value}]`: nothing else of the
  server's is passed on) and `:on_deadline` (extra teardown, called before the
  process is killed).

  `started?: false` means the marker never appeared: the command did not run, and
  `output` is what the sandbox said instead.
  """
  @spec run([String.t()], keyword()) :: {:ok, run()} | {:error, term()}
  def run([executable | args], opts) do
    case open(executable, args, Keyword.get(opts, :env, [])) do
      {:ok, port} ->
        scope = Keyword.fetch!(opts, :scope)
        os_pid = os_pid(port)
        if os_pid, do: Cleanup.add(scope, :process, fn -> OsProcess.kill_tree(os_pid) end)

        deadline = System.monotonic_time(:millisecond) + Keyword.fetch!(opts, :deadline_ms)
        result = collect(port, os_pid, deadline, opts, new_buffer())
        Cleanup.drop(scope, :process)
        {:ok, result}

      {:error, _} = error ->
        error
    end
  end

  # sobelow_skip ["CI.System"]
  defp open(executable, args, env) do
    keep = Map.new(env)

    cleared = for {name, _} <- System.get_env(), not Map.has_key?(keep, name), do: {name, false}

    port_env =
      for {name, value} <- ReleaseEnv.port_env(cleared ++ Map.to_list(keep)),
          do: {String.to_charlist(name), value && String.to_charlist(value)}

    {:ok,
     Port.open({:spawn_executable, executable}, [
       :binary,
       :exit_status,
       :stderr_to_stdout,
       :hide,
       args: args,
       env: port_env
     ])}
  rescue
    error -> {:error, {:spawn_failed, Exception.message(error)}}
  end

  defp os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} -> pid
      nil -> nil
    end
  end

  defp collect(port, os_pid, deadline, opts, acc) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, chunk}} ->
        collect(port, os_pid, deadline, opts, append(acc, chunk, Keyword.fetch!(opts, :token)))

      {^port, {:exit_status, status}} ->
        finish(acc, status, false)
    after
      remaining ->
        if on_deadline = opts[:on_deadline], do: on_deadline.()
        if os_pid, do: OsProcess.kill_tree(os_pid)
        close(port)
        finish(acc, 124, true)
    end
  end

  defp close(port) do
    Port.close(port)
  rescue
    ArgumentError -> true
  after
    flush(port)
  end

  defp flush(port) do
    receive do
      {^port, _} -> flush(port)
    after
      0 -> :ok
    end
  end

  @typedoc "Output collected so far: `:after` once the marker has been seen."
  @type buffer :: {:before | :after, binary()}

  @doc false
  @spec new_buffer() :: buffer()
  def new_buffer, do: {:before, ""}

  @doc false
  # Before the marker only what the sandbox itself says is kept; after it, the
  # command's output, trimmed to its tail as it grows.
  @spec append(buffer(), binary(), String.t()) :: buffer()
  def append({:before, buffer}, chunk, token) do
    buffer = buffer <> chunk

    case :binary.split(buffer, token <> "\n") do
      [_noise, rest] -> append({:after, ""}, rest, token)
      [_] -> {:before, tail(buffer, @max_output)}
    end
  end

  def append({:after, buffer}, chunk, _token) do
    buffer = buffer <> chunk

    if byte_size(buffer) > 2 * @max_output,
      do: {:after, tail(buffer, @max_output)},
      else: {:after, buffer}
  end

  @doc false
  @spec finish(buffer(), non_neg_integer(), boolean()) :: run()
  def finish({phase, buffer}, status, deadline?) do
    %{
      exit_status: status,
      output: buffer |> tail(@max_output) |> String.replace_invalid(),
      started?: phase == :after,
      deadline?: deadline?
    }
  end

  defp tail(binary, max) when byte_size(binary) <= max, do: binary
  defp tail(binary, max), do: binary_part(binary, byte_size(binary) - max, max)
end
