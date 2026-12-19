defmodule ArchetoCli.Cmd.PodModeRefusalTest do
  # async: false — sets WARDMAST_POD_MODE in the global environment.
  use ArchetoCli.CliCase, async: false

  alias ArchetoCli.Cmd.{ReleaseDeploy, SelfUpdate}

  setup do
    System.put_env("WARDMAST_POD_MODE", "1")
    on_exit(fn -> System.delete_env("WARDMAST_POD_MODE") end)
  end

  test "arb server deploy refuses in pod mode, before touching anything" do
    {_out, err, code} = capture(fn -> ReleaseDeploy.run(["--version", "v1.2.3"]) end)
    assert code == 1
    assert err =~ "pod mode"
    assert err =~ "image is the release"
  end

  test "arb server deploy --local refuses too" do
    {_out, err, code} = capture(fn -> ReleaseDeploy.run(["--local", "/nonexistent"]) end)
    assert code == 1
    assert err =~ "pod mode"
  end

  test "arb self-update refuses in pod mode" do
    {_out, err, code} = capture(fn -> SelfUpdate.run([]) end)
    assert code == 1
    assert err =~ "pod mode"
  end

  test "--help still prints the usage in pod mode" do
    {out, _err, code} = capture(fn -> ReleaseDeploy.run(["--help"]) end)
    assert code == 0
    refute out =~ "pod mode"
  end

  test "without pod mode neither command mentions it" do
    System.delete_env("WARDMAST_POD_MODE")

    {_out, err, _code} =
      capture(fn -> ReleaseDeploy.run(["--version", "v1.2.3", "--local", "x"]) end)

    refute err =~ "pod mode"
  end
end
