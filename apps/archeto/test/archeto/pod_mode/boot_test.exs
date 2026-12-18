defmodule Archeto.PodMode.BootTest do
  use ExUnit.Case, async: false

  alias Archeto.PodMode.Boot

  @moduletag :tmp_dir

  test "sweep_node_checkout/1 empties the node-checkout scratch and keeps the directory",
       %{tmp_dir: home} do
    scratch = Path.join(home, "node-checkout")
    File.mkdir_p!(Path.join(scratch, "quarantine-run1-1.git/objects"))
    File.write!(Path.join(scratch, "seed-run1-1.bundle"), "stale")
    File.write!(Path.join(scratch, "up-run2-2.bundle"), "stale")

    assert {:ok, 3} = Boot.sweep_node_checkout(home)
    assert File.ls!(scratch) == []
  end

  test "sweeping when the scratch does not exist is a no-op", %{tmp_dir: home} do
    assert {:ok, 0} = Boot.sweep_node_checkout(home)
    refute File.exists?(Path.join(home, "node-checkout"))
  end

  test "only the node-checkout directory is touched", %{tmp_dir: home} do
    File.mkdir_p!(Path.join(home, "node-checkout"))
    File.write!(Path.join(home, "install-id"), "keep")
    File.write!(Path.join([home, "node-checkout", "x.bundle"]), "gone")
    assert {:ok, 1} = Boot.sweep_node_checkout(home)
    assert File.read!(Path.join(home, "install-id")) == "keep"
  end

  test "run/1 sweeps only in pod mode", %{tmp_dir: home} do
    prior = Application.get_env(:archeto, Archeto.PodMode)

    on_exit(fn ->
      if prior,
        do: Application.put_env(:archeto, Archeto.PodMode, prior),
        else: Application.delete_env(:archeto, Archeto.PodMode)
    end)

    scratch = Path.join(home, "node-checkout")
    File.mkdir_p!(scratch)
    File.write!(Path.join(scratch, "a.bundle"), "x")

    Application.put_env(:archeto, Archeto.PodMode, enabled: false)
    assert Boot.run(home) == :skipped
    assert File.exists?(Path.join(scratch, "a.bundle"))

    Application.put_env(:archeto, Archeto.PodMode, enabled: true)
    assert Boot.run(home) == :ok
    refute File.exists?(Path.join(scratch, "a.bundle"))
  end
end
