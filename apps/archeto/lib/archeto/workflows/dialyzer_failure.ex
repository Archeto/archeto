defmodule Archeto.Workflows.DialyzerFailure do
  @moduledoc """
  Says whether a failing CI check is a dialyzer failure, for the briefings that
  steer a memory-capped worker away from `mix dialyzer` (bd-614852): building
  the PLT does not fit a cluster pod's memory cap, and a pass that tries is
  OOM-killed with nothing pushed.
  """

  # What dialyxir prints: a warning (`lib/foo.ex:12:invalid_contract`, with an
  # optional column, then nothing but a colour reset) or its run banner/verdict.
  @output [
    ~r/\.ex:\d+(?::\d+)?:[a-z_]+(?:\e\[[0-9;]*m)?\s*$/m,
    ~r/Starting Dialyzer|done \(warnings were emitted\)|Total errors: \d+, Skipped:/
  ]

  # The adapters' saved job logs; anything larger is not scanned.
  @max_log_bytes 64 * 1024 * 1024

  @doc """
  True when any check's log excerpt or saved full log (`log_path`) holds
  dialyzer output. A check with no log at all is judged by its name.
  """
  @spec detected?([map()]) :: boolean()
  def detected?(checks) when is_list(checks), do: Enum.any?(checks, &dialyzer?/1)

  defp dialyzer?(check) do
    summary = to_string(field(check, :summary))
    log = read_log(field(check, :log_path))

    if summary == "" and is_nil(log),
      do: to_string(field(check, :name)) =~ ~r/dialyzer/i,
      else: output?(summary) or output?(log)
  end

  defp field(check, key), do: Map.get(check, key) || Map.get(check, Atom.to_string(key))

  defp output?(nil), do: false
  defp output?(text), do: Enum.any?(@output, &Regex.match?(&1, text))

  defp read_log(path) when is_binary(path) do
    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_log_bytes <-
           File.stat(path),
         {:ok, log} <- File.read(path) do
      log
    else
      _ -> nil
    end
  end

  defp read_log(_), do: nil
end
