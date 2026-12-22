defmodule ArchetoWeb.TmpCleanup do
  @moduledoc """
  Tolerant `on_exit` directory removal for tests.

  A writer (jail/executor, egress, stub podman) can still be creating files
  while a test root is removed, so a bare `File.rm_rf!/1` can raise
  `:eexist`/`ENOTEMPTY`. This retries until the tree is gone and never raises;
  a path that is already gone is fine.
  """

  @doc "Remove `path` recursively, retrying while a writer races the removal."
  @spec rm_rf_settled(Path.t(), pos_integer()) :: :ok
  def rm_rf_settled(path, attempts \\ 20) do
    _ = Archeto.Worker.RunTmp.force_rm_rf(path)

    cond do
      not File.exists?(path) ->
        :ok

      attempts <= 1 ->
        _ = File.rm_rf(path)
        :ok

      true ->
        Process.sleep(50)
        rm_rf_settled(path, attempts - 1)
    end
  end
end
