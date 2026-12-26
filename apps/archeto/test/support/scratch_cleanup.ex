defmodule Archeto.Test.ScratchCleanup do
  @moduledoc """
  Scratch-directory teardown for tests that run a real CLI in it.

  `File.rm_rf!/1` in `on_exit` fails a test that already passed when a process
  the CLI left behind is still writing there: the directory is not empty by the
  time it is removed, reported as `:eexist` ("file already exists"; bd-dexrkk).
  """

  @doc """
  Remove `path`, retrying `:attempts` times `:delay_ms` apart. Never raises: a
  directory that still cannot be removed is warned about on stderr and returned
  as `{:error, reason, file}`.
  """
  @spec rm_rf(Path.t(), keyword()) :: :ok | {:error, File.posix(), binary()}
  def rm_rf(path, opts \\ []) do
    attempts = Keyword.get(opts, :attempts, 20)
    delay_ms = Keyword.get(opts, :delay_ms, 100)

    case File.rm_rf(path) do
      {:ok, _removed} ->
        :ok

      {:error, _reason, _file} when attempts > 1 ->
        Process.sleep(delay_ms)
        rm_rf(path, attempts: attempts - 1, delay_ms: delay_ms)

      {:error, reason, file} = error ->
        IO.warn("could not remove #{path}: #{:file.format_error(reason)} at #{file}", [])
        error
    end
  end
end
