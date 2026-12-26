defmodule Archeto.Test.ScratchCleanupTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Archeto.Test.ScratchCleanup

  @moduletag :tmp_dir

  # A read-only directory is an entry `File.rm_rf/1` cannot remove, the same
  # kind of failure as a directory another process is still writing into.
  setup %{tmp_dir: tmp_dir} do
    base = Path.join(tmp_dir, "base")
    locked = Path.join(base, "locked")
    File.mkdir_p!(locked)
    File.write!(Path.join(locked, "file"), "x")
    File.chmod!(locked, 0o500)
    on_exit(fn -> File.chmod(locked, 0o700) end)

    %{base: base, locked: locked}
  end

  test "retries until the directory can be removed", %{base: base, locked: locked} do
    Task.start_link(fn ->
      Process.sleep(100)
      File.chmod!(locked, 0o700)
    end)

    assert ScratchCleanup.rm_rf(base, attempts: 100, delay_ms: 20) == :ok
    refute File.exists?(base)
  end

  test "gives up after its attempts with a warning instead of raising", %{base: base} do
    warning =
      capture_io(:stderr, fn ->
        assert {:error, :eexist, ^base} = ScratchCleanup.rm_rf(base, attempts: 2, delay_ms: 1)
      end)

    assert warning =~ base
  end
end
