defmodule Archeto.Release.PodModeUpdateTest do
  @moduledoc """
  K8S-14 (bd-7n30mb) / K8S-7 (bd-d7mksj): in pod mode the image is the release, so the
  server's own update paths (the dashboard's Update button, `POST /api/release/deploy`)
  never swap or restart anything. They answer with the exact `helm upgrade` instead, and
  an update check still reports that a new version is out.
  """
  use ExUnit.Case, async: false

  alias Archeto.PodMode
  alias Archeto.Release.{InstallKind, SelfDeploy, UpdateCheck}

  @env %{
    "ARCHETO_HELM_RELEASE" => "archeto",
    "ARCHETO_HELM_NAMESPACE" => "tools",
    "ARCHETO_CHART_REF" => "oci://ghcr.io/archeto/charts/archeto"
  }

  @helm "helm upgrade archeto oci://ghcr.io/archeto/charts/archeto --version 1.2.3 " <>
          "-n tools --reuse-values --set image.tag=v1.2.3"

  setup do
    prior = Application.get_env(:archeto, PodMode)

    on_exit(fn ->
      if prior,
        do: Application.put_env(:archeto, PodMode, prior),
        else: Application.delete_env(:archeto, PodMode)
    end)

    Application.put_env(:archeto, PodMode, enabled: true, env: @env)
    :ok
  end

  test "SelfDeploy.start/2 refuses with the helm command for the tag it was asked for" do
    assert {:error, {:managed_elsewhere, message}} = SelfDeploy.start("v1.2.3")
    assert message =~ "pod mode"
    assert message =~ @helm
  end

  test "SelfDeploy.start/2 refuses a bad tag too, with a placeholder version, never raw input" do
    assert {:error, {:managed_elsewhere, message}} = SelfDeploy.start("not-a-tag")
    assert message =~ "--version <version>"
    refute message =~ "not-a-tag"
  end

  test "the dashboard gets the helm command as install instructions" do
    assert InstallKind.update_instructions("v1.2.3") =~ @helm
    assert PodMode.helm_command("v1.2.3") == @helm
  end

  test "resolve_tag/2 refuses first, so no update-check state can turn it into a no-update answer" do
    for requested <- [nil, "", "v1.2.3", "main"],
        update <- [
          %{update_available?: false, latest: nil},
          %{update_available?: true, latest: "v1.2.3"}
        ] do
      assert {:error, {:managed_elsewhere, message}} = SelfDeploy.resolve_tag(requested, update)
      assert message =~ "pod mode"
    end
  end

  test "resolve_tag/2 names the version the operator asked for, else the latest" do
    update = %{update_available?: true, latest: "v1.2.3"}
    assert {:error, {:managed_elsewhere, from_update}} = SelfDeploy.resolve_tag(nil, update)
    assert from_update =~ "--version 1.2.3 "

    assert {:error, {:managed_elsewhere, asked}} = SelfDeploy.resolve_tag("v2.0.0", update)
    assert asked =~ "--version 2.0.0 "
    assert asked =~ "image.tag=v2.0.0"
  end

  test "an update check still reports a new version in pod mode, and only reads release metadata" do
    name = :"update_check_pod_#{System.unique_integer([:positive])}"
    test_pid = self()

    Req.Test.stub(name, fn conn ->
      send(test_pid, {:requested, conn.request_path})
      Req.Test.json(conn, %{"tag_name" => "v1.2.3", "html_url" => "u", "assets" => []})
    end)

    pid =
      start_supervised!(
        {UpdateCheck,
         name: name,
         enabled: true,
         repo: "acme/archeto",
         running_version: "1.0.0",
         initial_delay_ms: :infinity,
         req_options: [plug: {Req.Test, name}]}
      )

    Req.Test.allow(name, self(), pid)

    assert %{update_available?: true, latest: "v1.2.3"} = UpdateCheck.check_now(name)
    # The release record, never an asset download.
    assert_received {:requested, path}
    assert path =~ "/releases/"
  end

  test "outside pod mode neither refuses" do
    Application.put_env(:archeto, PodMode, enabled: false)
    refute match?({:error, {:managed_elsewhere, _}}, SelfDeploy.start("not-a-tag"))
    assert {:error, :invalid_tag} = SelfDeploy.start("not-a-tag")
  end
end
