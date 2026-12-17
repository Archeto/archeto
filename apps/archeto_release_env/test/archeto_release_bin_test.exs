defmodule Archeto.ReleaseBinTest do
  use ExUnit.Case, async: true

  alias Archeto.ReleaseBin

  @moduletag :tmp_dir

  defp release!(dir, scripts) do
    File.mkdir_p!(Path.join(dir, "bin"))
    for name <- scripts, do: File.write!(Path.join([dir, "bin", name]), "#!/bin/sh\n")
    dir
  end

  test "a release from the rename on runs bin/archeto, even with the shim beside it", %{
    tmp_dir: dir
  } do
    release!(dir, ["archeto", "wardmast"])

    assert ReleaseBin.find(dir) ==
             {:ok, %{bin: Path.join(dir, "bin/archeto"), namespace: "Archeto"}}

    assert ReleaseBin.release?(dir)
  end

  test "a release from before the rename runs the old script and has the old namespace", %{
    tmp_dir: dir
  } do
    release!(dir, ["wardmast"])

    assert ReleaseBin.find(dir) ==
             {:ok, %{bin: Path.join([dir, "bin", "wardmast"]), namespace: "Wardmast"}}

    assert ReleaseBin.release?(dir)
  end

  test "anything else is not a release", %{tmp_dir: dir} do
    assert ReleaseBin.find(dir) == :error
    refute ReleaseBin.release?(dir)

    File.mkdir_p!(Path.join(dir, "bin/archeto"))
    release!(dir, ["ward"])
    assert ReleaseBin.find(dir) == :error
    refute ReleaseBin.release?(Path.join(dir, "missing"))
  end

  test "names/0 lists the start scripts newest first" do
    assert ReleaseBin.names() == ["archeto", "wardmast"]
  end
end
