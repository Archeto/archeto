defmodule ArchetoWeb.UpdatePodModeTest do
  @moduledoc """
  K8S-7 (bd-d7mksj): in pod mode the dashboard's update notice does not offer the systemd
  swap. It shows the exact `helm upgrade` for the new version, with a copy button.
  """
  use ArchetoWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Archeto.PodMode
  alias Archeto.Release.UpdateCheck

  @env %{
    "ARCHETO_HELM_RELEASE" => "archeto",
    "ARCHETO_HELM_NAMESPACE" => "tools",
    "ARCHETO_CHART_REF" => "oci://ghcr.io/archeto/charts/archeto"
  }

  @helm "helm upgrade archeto oci://ghcr.io/archeto/charts/archeto --version 99.0.0 " <>
          "-n tools --reuse-values --set image.tag=v99.0.0"

  setup do
    prior = Application.get_env(:archeto, PodMode)

    on_exit(fn ->
      if prior,
        do: Application.put_env(:archeto, PodMode, prior),
        else: Application.delete_env(:archeto, PodMode)
    end)

    Req.Test.stub(
      UpdateCheck,
      &Req.Test.json(&1, %{"tag_name" => "v99.0.0", "html_url" => "https://example.test/r"})
    )

    pid =
      start_supervised!(
        {UpdateCheck,
         enabled: true,
         repo: "acme/archeto",
         running_version: "0.2.0",
         initial_delay_ms: :infinity,
         req_options: [plug: {Req.Test, UpdateCheck}]}
      )

    Req.Test.allow(UpdateCheck, self(), pid)
    UpdateCheck.check_now()
    :ok
  end

  test "pod mode: the notice shows the helm command with a copy button, not the Update button",
       %{conn: conn} do
    Application.put_env(:archeto, PodMode, enabled: true, env: @env)

    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#update-available")
    assert has_element?(view, "#update-helm-command", @helm)
    assert has_element?(view, "#update-helm-copy[data-copy-value='#{@helm}']")
    assert has_element?(view, "#update-release-link")

    refute has_element?(view, "#update-deploy-button")
    refute has_element?(view, "#update-deploy-form")
    refute has_element?(view, "#update-deploy-command")
  end

  test "pod mode: /about shows the same command", %{conn: conn} do
    Application.put_env(:archeto, PodMode, enabled: true, env: @env)

    doc = conn |> get(~p"/about") |> html_response(200) |> LazyHTML.from_fragment()

    assert doc |> LazyHTML.query("#update-helm-command") |> LazyHTML.text() |> String.trim() ==
             @helm

    assert Enum.count(LazyHTML.query(doc, "#update-deploy-form")) == 0
  end

  test "host mode: the Update button and the deploy command are unchanged", %{conn: conn} do
    Application.put_env(:archeto, PodMode, enabled: false)

    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#update-deploy-button", "Update to v99.0.0")
    assert has_element?(view, "#update-deploy-command", "archeto server deploy")
    refute has_element?(view, "#update-helm-command")
    refute has_element?(view, "#update-helm-copy")
  end
end
