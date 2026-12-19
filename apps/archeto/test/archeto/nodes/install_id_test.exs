defmodule Archeto.Nodes.InstallIdTest do
  use ExUnit.Case, async: true

  alias Archeto.Nodes.InstallId

  @moduletag :tmp_dir

  test "is minted once, persisted next to arbiter.pid, and stable", %{tmp_dir: home} do
    id = InstallId.get(home)

    assert id =~ ~r/\A[a-z0-9]{16,}\z/
    assert File.read!(Path.join(home, "install-id")) |> String.trim() == id
    assert InstallId.get(home) == id
  end

  test "two data homes are two installs", %{tmp_dir: home} do
    a = InstallId.get(Path.join(home, "a"))
    b = InstallId.get(Path.join(home, "b"))
    refute a == b
  end

  test "an unreadable or malformed file is replaced, never trusted", %{tmp_dir: home} do
    File.write!(Path.join(home, "install-id"), "not an id!\n")
    id = InstallId.get(home)
    assert id =~ ~r/\A[a-z0-9]{16,}\z/
  end
end

defmodule Archeto.Nodes.InstallIdPodModeTest do
  # K8S-14 (bd-7n30mb): in pod mode the install id comes from config, so a new pod
  # keeps the id its node containers are labelled with.
  use ExUnit.Case, async: false

  alias Archeto.Nodes.InstallId
  alias Archeto.PodMode

  @moduletag :tmp_dir

  setup do
    prior = Application.get_env(:archeto, PodMode)

    on_exit(fn ->
      if prior,
        do: Application.put_env(:archeto, PodMode, prior),
        else: Application.delete_env(:archeto, PodMode)
    end)
  end

  defp pod_env(extra),
    do:
      Application.put_env(:archeto, PodMode, env: Map.merge(%{"WARDMAST_POD_MODE" => "1"}, extra))

  test "the configured id wins over the data-home file and nothing is written", %{tmp_dir: home} do
    File.write!(Path.join(home, "install-id"), "fromthefile0123456789\n")
    pod_env(%{"WARDMAST_INSTALL_ID" => "fromconfig0123456789"})

    assert InstallId.get(home) == "fromconfig0123456789"
    assert File.read!(Path.join(home, "install-id")) == "fromthefile0123456789\n"
  end

  test "a new pod on an empty volume gets the same id as the old one", %{tmp_dir: home} do
    pod_env(%{"WARDMAST_INSTALL_ID" => "stable0123456789abcd"})
    assert InstallId.get(Path.join(home, "pod-a")) == InstallId.get(Path.join(home, "pod-b"))
    refute File.exists?(Path.join([home, "pod-a", "install-id"]))
  end

  test "without a configured id pod mode still falls back to the file", %{tmp_dir: home} do
    pod_env(%{})
    id = InstallId.get(home)
    assert File.read!(Path.join(home, "install-id")) |> String.trim() == id
  end

  test "a malformed configured id refuses rather than minting a new one", %{tmp_dir: home} do
    pod_env(%{"WARDMAST_INSTALL_ID" => "BAD ID"})
    assert_raise ArgumentError, ~r/WARDMAST_INSTALL_ID/, fn -> InstallId.get(home) end
    refute File.exists?(Path.join(home, "install-id"))
  end

  test "outside pod mode the configured id is ignored", %{tmp_dir: home} do
    Application.put_env(:archeto, PodMode,
      env: %{"WARDMAST_INSTALL_ID" => "fromconfig0123456789"}
    )

    refute InstallId.get(home) == "fromconfig0123456789"
  end
end
