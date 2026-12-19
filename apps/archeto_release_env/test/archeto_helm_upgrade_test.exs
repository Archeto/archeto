defmodule Archeto.HelmUpgradeTest do
  use ExUnit.Case, async: true

  alias Archeto.HelmUpgrade

  @env %{
    "ARCHETO_HELM_RELEASE" => "archeto",
    "ARCHETO_HELM_NAMESPACE" => "tools",
    "ARCHETO_CHART_REF" => "oci://ghcr.io/archeto/charts/archeto"
  }

  describe "command/2" do
    test "is the ready-to-run helm upgrade, chart version without v, image tag with v" do
      assert HelmUpgrade.command("v1.2.3", @env) ==
               "helm upgrade archeto oci://ghcr.io/archeto/charts/archeto --version 1.2.3 " <>
                 "-n tools --reuse-values --set image.tag=v1.2.3"
    end

    test "takes the version with or without the leading v" do
      assert HelmUpgrade.command("1.2.3", @env) == HelmUpgrade.command("v1.2.3", @env)
    end

    test "release, namespace and chart come from the pod's env" do
      env = %{
        "ARCHETO_HELM_RELEASE" => "prod-archeto",
        "ARCHETO_HELM_NAMESPACE" => "archeto-prod",
        "ARCHETO_CHART_REF" => "oci://registry.example.com/mirror/archeto"
      }

      assert HelmUpgrade.command("v2.0.0", env) ==
               "helm upgrade prod-archeto oci://registry.example.com/mirror/archeto " <>
                 "--version 2.0.0 -n archeto-prod --reuse-values --set image.tag=v2.0.0"
    end

    test "falls back to the published chart and placeholders when the env is not set" do
      assert HelmUpgrade.command("v1.2.3", %{}) ==
               "helm upgrade <release> oci://ghcr.io/archeto/charts/archeto --version 1.2.3 " <>
                 "-n <namespace> --reuse-values --set image.tag=v1.2.3"
    end

    test "an unknown or malformed version becomes a placeholder, never raw input" do
      for bad <- [nil, "", "main", "v1.2", "v1.2.3; rm -rf /"] do
        assert HelmUpgrade.command(bad, @env) =~ "--version <version> "
        assert HelmUpgrade.command(bad, @env) =~ "image.tag=v<version>"
      end
    end

    test "a value with shell metacharacters is single-quoted" do
      env = Map.put(@env, "ARCHETO_HELM_RELEASE", "a b; echo hi")
      assert HelmUpgrade.command("v1.2.3", env) =~ "helm upgrade 'a b; echo hi' oci://"
    end

    test "an install pinned by digest also clears the digest, which would win over the tag" do
      env =
        Map.put(
          @env,
          "ARCHETO_IMAGE",
          "ghcr.io/archeto/archeto-server@sha256:" <> String.duplicate("a", 64)
        )

      assert HelmUpgrade.command("v1.2.3", env) =~
               "--set image.tag=v1.2.3 --set image.digest=\"\""
    end

    test "a tag-pinned install does not mention the digest" do
      env = Map.put(@env, "ARCHETO_IMAGE", "ghcr.io/archeto/archeto-server:v1.0.0")
      refute HelmUpgrade.command("v1.2.3", env) =~ "digest"
    end
  end

  describe "instructions/2" do
    test "says why there is no self-update and carries the command" do
      text = HelmUpgrade.instructions("v1.2.3", @env)
      assert text =~ "pod mode"
      assert text =~ "image is the release"
      assert text =~ HelmUpgrade.command("v1.2.3", @env)
    end
  end

  test "details/1 reports what was configured and what was not" do
    assert %{release: "archeto", namespace: "tools"} = HelmUpgrade.details(@env)
    assert %{release: nil, namespace: nil} = HelmUpgrade.details(%{})
  end
end
