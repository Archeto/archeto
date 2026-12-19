defmodule Archeto.Nodes.AgentPodReleaseTagTest do
  # Pod mode has no `current` symlink (the image is the release), so the running
  # release is named by the app version. Global PodMode config: not async.
  use ExUnit.Case, async: false

  alias Archeto.Nodes.Agent
  alias Archeto.PodMode

  @moduletag :tmp_dir

  setup do
    prior = Application.get_env(:archeto, PodMode)

    on_exit(fn ->
      if prior,
        do: Application.put_env(:archeto, PodMode, prior),
        else: Application.delete_env(:archeto, PodMode)
    end)

    :ok
  end

  test "pod mode without a current symlink names the running version", %{tmp_dir: home} do
    Application.put_env(:archeto, PodMode, enabled: true)

    tag = Agent.release_tag(home)
    assert tag == "v" <> Archeto.Version.app_version()
  end

  test "outside pod mode a missing current symlink is still nil", %{tmp_dir: home} do
    Application.put_env(:archeto, PodMode, enabled: false)
    assert Agent.release_tag(home) == nil
  end

  test "a current symlink still wins in pod mode", %{tmp_dir: home} do
    Application.put_env(:archeto, PodMode, enabled: true)
    File.mkdir_p!(Path.join([home, "releases", "v1.2.3"]))
    File.ln_s!(Path.join([home, "releases", "v1.2.3"]), Path.join(home, "current"))
    assert Agent.release_tag(home) == "v1.2.3"
  end
end
