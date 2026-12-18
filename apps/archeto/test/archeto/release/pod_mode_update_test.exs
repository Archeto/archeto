defmodule Archeto.Release.PodModeUpdateTest do
  @moduledoc """
  K8S-14 (bd-7n30mb): in pod mode the image is the release, so the server's own
  update paths (the dashboard's Update button, `POST /api/release/deploy`) refuse.
  """
  use ExUnit.Case, async: false

  alias Archeto.PodMode
  alias Archeto.Release.{InstallKind, SelfDeploy}

  setup do
    prior = Application.get_env(:archeto, PodMode)

    on_exit(fn ->
      if prior,
        do: Application.put_env(:archeto, PodMode, prior),
        else: Application.delete_env(:archeto, PodMode)
    end)

    :ok
  end

  test "SelfDeploy.start/2 refuses with the pod-mode message, whatever the tag" do
    Application.put_env(:archeto, PodMode, enabled: true)

    for tag <- ["v1.2.3", "not-a-tag"] do
      assert {:error, {:managed_elsewhere, message}} = SelfDeploy.start(tag)
      assert message == PodMode.update_refusal()
    end
  end

  test "the dashboard gets the refusal as install instructions, so it shows text, not a button" do
    Application.put_env(:archeto, PodMode, enabled: true)
    assert InstallKind.update_instructions("v1.2.3") == PodMode.update_refusal()
  end

  test "resolve_tag/2 refuses first, so no update-check state can turn it into a no-update answer" do
    Application.put_env(:archeto, PodMode, enabled: true)

    for requested <- [nil, "", "v1.2.3", "main"],
        update <- [
          %{update_available?: false, latest: nil},
          %{update_available?: true, latest: "v9.9.9"}
        ] do
      assert {:error, {:managed_elsewhere, message}} = SelfDeploy.resolve_tag(requested, update)
      assert message == PodMode.update_refusal()
    end
  end

  test "outside pod mode neither refuses" do
    Application.put_env(:archeto, PodMode, enabled: false)
    refute match?({:error, {:managed_elsewhere, _}}, SelfDeploy.start("not-a-tag"))
    assert {:error, :invalid_tag} = SelfDeploy.start("not-a-tag")
  end
end
