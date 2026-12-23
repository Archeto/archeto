defmodule Archeto.Nodes.ClusterInstallReleaseDefaultsTest do
  use ExUnit.Case, async: true

  alias Archeto.NodeAgent.K8s.InstallManifest
  alias Archeto.Nodes.ClusterInstall

  @chart_values Path.expand("../../../../../charts/archeto-node/values.yaml", __DIR__)
  @release_yml Path.expand("../../../../../.github/workflows/release.yml", __DIR__)
  @names_script Path.expand("../../../../../scripts/release-ghcr-names.sh", __DIR__)

  # Release CI publishes under ghcr.io/${OWNER}; the owner is this repo's.
  @owner "archeto"

  test "chart defaults point where release CI publishes" do
    values = File.read!(@chart_values)
    release = File.read!(@release_yml)

    # release CI takes every name from scripts/release-ghcr-names.sh (tested in archeto_cli)
    assert release =~ ~s(scripts/release-ghcr-names.sh "${OWNER}")
    {names, 0} = System.cmd("bash", [@names_script, @owner])
    assert names =~ "CONTROLLER=ghcr.io/#{@owner}/archeto-controller\n"
    assert names =~ "CHARTS=oci://ghcr.io/#{@owner}/charts\n"
    assert names =~ "CHART_REPO=ghcr.io/#{@owner}/charts/archeto-node\n"
    assert values =~ "repository: ghcr.io/#{@owner}/archeto-controller"
    assert values =~ "chartRef: oci://ghcr.io/#{@owner}/charts/archeto-node"
    assert ClusterInstall.chart_ref() =~ "oci://ghcr.io/#{@owner}/charts/archeto-node"
  end

  test "values emit image.repository and image.tag when the server names them" do
    {:ok, spec} = InstallManifest.parse(%{"name" => "n1", "primary_cidrs" => "100.64.0.10/32"})

    {:ok, values} =
      InstallManifest.values(spec,
        primary_url: "https://a.example.test",
        image_repository: "ghcr.io/#{@owner}/archeto-controller",
        image_tag: "1.2.3"
      )

    assert values["image"] == %{
             "repository" => "ghcr.io/#{@owner}/archeto-controller",
             "tag" => "1.2.3"
           }
  end

  test "chart NOTES point a release still carrying the legacy chartRef at the archeto chart" do
    # `helm template` does not print NOTES and `helm install --dry-run` needs a cluster.
    notes =
      File.read!(Path.expand("../../../../../charts/archeto-node/templates/NOTES.txt", __DIR__))

    assert notes =~ "oci://ghcr.io/#{@owner}/charts/archeto-node"
    assert notes =~ "--set image.repository=ghcr.io/#{@owner}/archeto-controller"
    refute notes =~ "ghcr.io/wardmast/charts"
  end
end
