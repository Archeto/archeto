defmodule ArchetoCli.Cmd.PodModeRefusalTest do
  # async: false — sets WARDMAST_POD_MODE (and the pod's helm facts) in the global environment.
  use ArchetoCli.CliCase, async: false

  alias ArchetoCli.Cmd.{ReleaseDeploy, SelfUpdate}

  @vars ~w(WARDMAST_POD_MODE ARCHETO_HELM_RELEASE ARCHETO_HELM_NAMESPACE ARCHETO_CHART_REF
           ARCHETO_IMAGE ARB_DATA_HOME)

  setup do
    saved = Map.new(@vars, &{&1, System.get_env(&1)})

    # An isolated data home: the test then proves nothing is written into it.
    home = Path.join(System.tmp_dir!(), "arb-pod-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)

    System.put_env("WARDMAST_POD_MODE", "1")
    System.put_env("ARB_DATA_HOME", home)
    System.put_env("ARCHETO_HELM_RELEASE", "archeto")
    System.put_env("ARCHETO_HELM_NAMESPACE", "tools")
    System.put_env("ARCHETO_CHART_REF", "oci://ghcr.io/archeto/charts/archeto")
    System.delete_env("ARCHETO_IMAGE")

    on_exit(fn ->
      Enum.each(saved, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)

      File.rm_rf(home)
    end)

    {:ok, home: home}
  end

  test "archeto server deploy --version prints the ready-to-run helm upgrade and exits non-zero",
       %{home: home} do
    {out, err, code} = capture(fn -> ReleaseDeploy.run(["--version", "v1.2.3"]) end)

    assert code == 1

    assert String.trim(out) ==
             "helm upgrade archeto oci://ghcr.io/archeto/charts/archeto --version 1.2.3 " <>
               "-n tools --reuse-values --set image.tag=v1.2.3"

    assert err =~ "pod mode"
    assert err =~ "image is the release"

    # Nothing was touched: no releases/, no current, no deploy status file, no unit.
    assert File.ls!(home) == []
  end

  test "release, namespace and chart come from the pod's env" do
    System.put_env("ARCHETO_HELM_RELEASE", "prod")
    System.put_env("ARCHETO_HELM_NAMESPACE", "archeto-prod")
    System.put_env("ARCHETO_CHART_REF", "oci://registry.example.com/mirror/archeto")

    {out, _err, 1} = capture(fn -> ReleaseDeploy.run(["--version=v2.0.0", "--force"]) end)

    assert String.trim(out) ==
             "helm upgrade prod oci://registry.example.com/mirror/archeto --version 2.0.0 " <>
               "-n archeto-prod --reuse-values --set image.tag=v2.0.0"
  end

  test "without --version the command carries a <version> placeholder, still exiting non-zero" do
    {out, err, code} = capture(fn -> ReleaseDeploy.run([]) end)
    assert code == 1
    assert out =~ "--version <version> "
    assert err =~ "pod mode"
  end

  test "archeto server deploy --local refuses too, touching nothing", %{home: home} do
    {_out, err, code} = capture(fn -> ReleaseDeploy.run(["--local", "/nonexistent"]) end)
    assert code == 1
    assert err =~ "pod mode"
    assert File.ls!(home) == []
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
    refute out =~ "helm upgrade archeto"
  end

  test "without pod mode neither command mentions it, and no helm command is printed" do
    System.delete_env("WARDMAST_POD_MODE")

    {out, err, _code} =
      capture(fn -> ReleaseDeploy.run(["--version", "v1.2.3", "--local", "x"]) end)

    refute err =~ "pod mode"
    refute out =~ "helm upgrade"
  end
end
