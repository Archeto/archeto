defmodule ArchetoCli.Scripts.ReleaseGhcrNamesTest do
  @moduledoc """
  `scripts/release-ghcr-names.sh` and `scripts/stage-legacy-chart.sh` (bd-6e5shj,
  ARC-R4): release CI publishes the controller image, worker base and Helm chart as
  `ghcr.io/archeto/archeto-*` and, for the shim window, under the old
  `ghcr.io/wardmast/wardmast-*` names the pre-rename charts and servers pull.
  """
  use ExUnit.Case, async: true

  @moduletag :linux
  @names Path.expand("../../../../scripts/release-ghcr-names.sh", __DIR__)
  @stage Path.expand("../../../../scripts/stage-legacy-chart.sh", __DIR__)
  @chart Path.expand("../../../../charts/archeto-node", __DIR__)

  defp names(args, env \\ []) do
    {out, 0} = System.cmd("bash", [@names | args], env: env, stderr_to_stdout: true)

    out
    |> String.split("\n", trim: true)
    |> Map.new(fn line ->
      [k, v] = String.split(line, "=", parts: 2)
      {k, v}
    end)
  end

  test "new names live under the owner and say archeto" do
    n = names(["Archeto"])

    assert n["CONTROLLER"] == "ghcr.io/archeto/archeto-controller"
    assert n["WORKER_BASE"] == "ghcr.io/archeto/archeto-worker-base"
    assert n["CHARTS"] == "oci://ghcr.io/archeto/charts"
    assert n["CHART_REPO"] == "ghcr.io/archeto/charts/archeto-node"
  end

  test "legacy names are the pre-rename ones under the old owner" do
    n = names(["archeto"])

    assert n["LEGACY_OWNER"] == "wardmast"
    assert n["LEGACY_CONTROLLER"] == "ghcr.io/wardmast/wardmast-controller"
    assert n["LEGACY_WORKER_BASE"] == "ghcr.io/wardmast/wardmast-worker-base"
    assert n["LEGACY_CHARTS"] == "oci://ghcr.io/wardmast/charts"
    assert n["LEGACY_CHART_REPO"] == "ghcr.io/wardmast/charts/wardmast-node"
  end

  test "LEGACY_GHCR_OWNER overrides the old owner" do
    n = names(["archeto"], [{"LEGACY_GHCR_OWNER", "Old-Org"}])
    assert n["LEGACY_CONTROLLER"] == "ghcr.io/old-org/wardmast-controller"
  end

  test "refuses a missing or malformed owner" do
    assert {_, status} = System.cmd("bash", [@names], stderr_to_stdout: true)
    assert status != 0
    assert {_, status} = System.cmd("bash", [@names, "bad owner/x"], stderr_to_stdout: true)
    assert status != 0
  end

  describe "stage-legacy-chart.sh" do
    setup do
      out = Path.join(System.tmp_dir!(), "wm-chart-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(out) end)
      {:ok, out: out}
    end

    test "renames the chart and repoints its default image and chartRef", %{out: out} do
      {_, 0} = System.cmd("bash", [@stage, @chart, out, "wardmast"], stderr_to_stdout: true)

      chart = File.read!(Path.join(out, "Chart.yaml"))
      values = File.read!(Path.join(out, "values.yaml"))

      assert chart =~ ~r/^name: wardmast-node$/m
      refute chart =~ ~r/^name: archeto-node$/m
      assert values =~ "repository: ghcr.io/wardmast/wardmast-controller"
      assert values =~ "chartRef: oci://ghcr.io/wardmast/charts/wardmast-node"
      refute values =~ "archeto-controller"

      # the templates ride along untouched
      assert File.exists?(Path.join(out, "templates/_helpers.tpl"))

      assert File.read!(Path.join(out, "templates/_helpers.tpl")) ==
               File.read!(Path.join(@chart, "templates/_helpers.tpl"))
    end

    test "refuses an existing output directory", %{out: out} do
      File.mkdir_p!(out)

      assert {_, status} =
               System.cmd("bash", [@stage, @chart, out, "wardmast"], stderr_to_stdout: true)

      assert status != 0
    end
  end
end
