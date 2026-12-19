defmodule Archeto.NodeAgent.K8s.HelmChartMigrationTest do
  @moduledoc """
  ARC-R6 (bd-o113bj): moving a cluster install from the `wardmast-node` chart to the
  `archeto-node` chart is an in-place `helm upgrade` because every object name the chart
  renders is unchanged (`docs/migrate-to-archeto-cluster.md`). These tests pin that
  property, so a later rename of an object name cannot slip in without the runbook (and
  its Secret / Deployment-selector steps) being written first.

  The static tests read files and need nothing installed; the `:helm` tests render the
  chart and are skipped where `helm` is absent.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../../../../../../", __DIR__)
  @chart Path.join(@root, "charts/archeto-node")
  @runbook Path.join(@root, "docs/migrate-to-archeto-cluster.md")
  @helm System.find_executable("helm")

  @direct [
    "primary.url=https://arbiter.example.test",
    "networkPolicy.controllerEgress.primaryCIDRs={100.64.0.10/32,100.64.0.11/32}"
  ]

  # The (kind, name) set the installed wardmast-node 0.6.68 release owned on mesaana and the
  # archeto-node chart still renders with `mode=all` and no join token.
  @frozen_objects [
    {"ConfigMap", "wardmast-ca"},
    {"ConfigMap", "wardmast-controller-config"},
    {"Deployment", "wardmast-controller"},
    {"LimitRange", "wardmast-workers"},
    {"Lease", "wardmast-controller"},
    {"NetworkPolicy", "controller-egress"},
    {"NetworkPolicy", "controller-ingress-from-workers"},
    {"NetworkPolicy", "default-deny"},
    {"NetworkPolicy", "worker-to-controller"},
    {"PriorityClass", "wardmast-controller"},
    {"PriorityClass", "wardmast-worker"},
    {"ResourceQuota", "wardmast-workers"},
    {"Role", "wardmast-controller"},
    {"RoleBinding", "wardmast-controller"},
    {"Secret", "wardmast-controller-ca"},
    {"Secret", "wardmast-node-credential"},
    {"Service", "wardmast-controller"},
    {"ServiceAccount", "wardmast-controller"},
    {"ServiceAccount", "wardmast-worker"}
  ]

  describe "the runbook" do
    setup do
      {:ok, text: File.read!(@runbook)}
    end

    test "names the chart, image and release it moves between", %{text: text} do
      for needle <- [
            "oci://ghcr.io/archeto/charts/archeto-node",
            "ghcr.io/archeto/archeto-controller",
            "ghcr.io/wardmast/wardmast-controller",
            "wardmast-node",
            "--reset-then-reuse-values",
            "--set image.repository=",
            "--set image.tag=",
            "helm rollback",
            "helm template",
            "arbiter-workers",
            "tag:arbiter-node"
          ] do
        assert text =~ needle, "the runbook does not mention #{needle}"
      end
    end

    test "lists every object the chart renders, under the name it keeps", %{text: text} do
      for {kind, name} <- @frozen_objects do
        assert text =~ "`#{name}`", "the runbook's object table lacks #{kind}/#{name}"
      end
    end

    test "says what a later rename of an object name needs", %{text: text} do
      assert text =~ "Renaming an object"
      assert text =~ "immutable"
    end

    test "the chart still names every frozen object, in the template that renders it" do
      templates =
        @chart
        |> Path.join("templates/**/*.yaml")
        |> Path.wildcard()
        |> Enum.map_join("\n", &File.read!/1)

      for {kind, name} <- @frozen_objects do
        assert templates =~ ~r/^\s*name: #{Regex.escape(name)}$/m,
               "#{kind}/#{name} is no longer rendered by name; a rename needs the migration steps first"
      end
    end

    test "the chart keeps the part-of label the old release's objects carry" do
      helpers = File.read!(Path.join(@chart, "templates/_helpers.tpl"))
      assert helpers =~ "app.kubernetes.io/part-of: wardmast"
    end
  end

  describe "rendered (needs helm)" do
    @describetag :helm
    @describetag skip: is_nil(@helm) && "helm is not installed"

    test "mode all renders exactly the frozen (kind, name) set" do
      names =
        @direct |> render!() |> Enum.map(&identity/1) |> Enum.sort()

      assert names == Enum.sort(@frozen_objects)
    end

    test "the legacy and the new controller image render the same objects" do
      legacy =
        render!(@direct ++ ["image.repository=ghcr.io/wardmast/wardmast-controller"])

      current =
        render!(@direct ++ ["image.repository=ghcr.io/archeto/archeto-controller"])

      assert Enum.map(legacy, &identity/1) == Enum.map(current, &identity/1)

      assert image(legacy) =~ "ghcr.io/wardmast/wardmast-controller:"
      assert image(current) =~ "ghcr.io/archeto/archeto-controller:"
    end

    test "the Deployment selector, which Helm cannot change in place, is stable" do
      deployment = @direct |> render!() |> find!("Deployment", "wardmast-controller")

      assert deployment["spec"]["selector"]["matchLabels"] ==
               %{"app.kubernetes.io/name" => "wardmast-controller"}
    end

    test "objects stay readable by the old part-of label and carry the new chart name" do
      for doc <- render!(@direct) do
        labels = doc["metadata"]["labels"]
        assert labels["app.kubernetes.io/part-of"] == "wardmast"
        assert labels["helm.sh/chart"] =~ "archeto-node-"
      end
    end

    test "the release name, not the chart name, is the node name" do
      docs = render!(@direct, release: "mesaana")
      env = docs |> find!("Deployment", "wardmast-controller") |> controller_env()
      assert env["ARB_HELM_RELEASE"] == "mesaana"
      assert env["ARB_NODE_NAME"] == "mesaana"
    end
  end

  defp render!(sets, opts \\ []) do
    release = Keyword.get(opts, :release, "mesaana")
    args = Enum.flat_map(sets, &["--set", &1])

    {out, 0} =
      System.cmd(
        System.find_executable("helm"),
        ["template", release, @chart, "--namespace", "arbiter-workers"] ++ args,
        stderr_to_stdout: true
      )

    out |> YamlElixir.read_all_from_string!() |> Enum.reject(&(&1 in [nil, %{}]))
  end

  defp identity(%{"kind" => kind, "metadata" => %{"name" => name}}), do: {kind, name}

  defp find!(docs, kind, name) do
    Enum.find(docs, &(identity(&1) == {kind, name})) ||
      flunk("no #{kind}/#{name} in #{inspect(Enum.map(docs, &identity/1))}")
  end

  defp controller(deployment) do
    Enum.find(deployment["spec"]["template"]["spec"]["containers"], &(&1["name"] == "controller"))
  end

  defp image(docs),
    do: docs |> find!("Deployment", "wardmast-controller") |> controller() |> Map.fetch!("image")

  defp controller_env(deployment) do
    deployment |> controller() |> Map.fetch!("env") |> Map.new(&{&1["name"], &1["value"]})
  end
end
