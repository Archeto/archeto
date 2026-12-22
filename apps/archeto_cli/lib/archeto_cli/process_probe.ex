defmodule ArchetoCli.ProcessProbe do
  @moduledoc """
  Is a pid the desktop shell recorded still the same process? Mirrors
  `release_lock::start_time` in `desktop/shell-core`: a pid alone can be reused
  after its process dies, the pair (pid, start time) cannot.

  Read-only; never signals a process.
  """

  @doc """
  An opaque identity for the running process `pid`: field 22 of
  `/proc/<pid>/stat` on Linux, `ps -o lstart=` elsewhere. `nil` when there is
  no such process (a zombie counts as none) or it cannot be read.
  """
  @spec start_time(pos_integer()) :: String.t() | nil
  def start_time(pid) when is_integer(pid) do
    case File.read("/proc/#{pid}/stat") do
      {:ok, stat} -> proc_start_time(stat)
      {:error, _} -> ps_start_time(pid)
    end
  end

  # `pid (comm) state ppid …`: comm may contain ')', so split on the last one;
  # what follows starts at field 3 (state), so starttime is its 20th word.
  defp proc_start_time(stat) do
    case stat |> String.reverse() |> String.split(")", parts: 2) do
      [rest_rev, _] ->
        case rest_rev |> String.reverse() |> String.split() do
          ["Z" | _] -> nil
          fields -> Enum.at(fields, 19)
        end

      _ ->
        nil
    end
  end

  # `lstart` is formatted in the reader's time zone. The desktop app is started
  # by the GUI, normally with no `TZ`, so drop the shell's to read what it read.
  defp ps_start_time(pid) do
    case System.cmd("ps", ["-o", "lstart=", "-p", Integer.to_string(pid)],
           env: [{"LC_ALL", "C"}, {"TZ", nil}],
           stderr_to_stdout: true
         ) do
      {out, 0} -> out |> String.trim() |> presence()
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp presence(""), do: nil
  defp presence(s), do: s
end
