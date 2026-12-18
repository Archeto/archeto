defmodule Archeto.PodModeTest do
  use ExUnit.Case, async: false

  alias Archeto.PodMode

  setup do
    prior = Application.get_env(:archeto, PodMode)
    on_exit(fn -> restore(prior) end)
    :ok
  end

  defp restore(nil), do: Application.delete_env(:archeto, PodMode)
  defp restore(v), do: Application.put_env(:archeto, PodMode, v)

  defp with_env(env), do: Application.put_env(:archeto, PodMode, env: env)

  describe "enabled?/0" do
    test "is off with nothing set" do
      with_env(%{})
      refute PodMode.enabled?()
    end

    test "WARDMAST_POD_MODE switches it on, in every truthy spelling" do
      for v <- ["1", "true", "TRUE", "True", "yes", "on"] do
        with_env(%{"WARDMAST_POD_MODE" => v})
        assert PodMode.enabled?(), "#{v} should enable pod mode"
      end
    end

    test "a falsy or unknown value leaves it off" do
      for v <- ["0", "false", "", "nope"] do
        with_env(%{"WARDMAST_POD_MODE" => v})
        refute PodMode.enabled?()
      end
    end

    test "the :enabled app-config override wins over the environment" do
      Application.put_env(:archeto, PodMode, enabled: true, env: %{})
      assert PodMode.enabled?()
      Application.put_env(:archeto, PodMode, enabled: false, env: %{"WARDMAST_POD_MODE" => "1"})
      refute PodMode.enabled?()
    end
  end

  describe "install_id/0" do
    test "is :none outside pod mode, whatever is set" do
      with_env(%{"WARDMAST_INSTALL_ID" => "abcdefghij0123456789"})
      assert PodMode.install_id() == :none
    end

    test "reads WARDMAST_INSTALL_ID in pod mode" do
      with_env(%{"WARDMAST_POD_MODE" => "1", "WARDMAST_INSTALL_ID" => " abcdefghij0123456789\n"})
      assert PodMode.install_id() == {:ok, "abcdefghij0123456789"}
    end

    @tag :tmp_dir
    test "reads a mounted Secret file (WARDMAST_INSTALL_ID_FILE)", %{tmp_dir: dir} do
      path = Path.join(dir, "install-id")
      File.write!(path, "abcdefghij0123456789\n")
      with_env(%{"WARDMAST_POD_MODE" => "1", "WARDMAST_INSTALL_ID_FILE" => path})
      assert PodMode.install_id() == {:ok, "abcdefghij0123456789"}
    end

    test "is :none in pod mode when nothing is configured" do
      with_env(%{"WARDMAST_POD_MODE" => "1"})
      assert PodMode.install_id() == :none
    end

    test "a malformed id is an error, never trusted or replaced" do
      with_env(%{"WARDMAST_POD_MODE" => "1", "WARDMAST_INSTALL_ID" => "Not An Id!"})
      assert {:error, message} = PodMode.install_id()
      assert message =~ "WARDMAST_INSTALL_ID"
    end

    test "an unreadable file is an error" do
      with_env(%{"WARDMAST_POD_MODE" => "1", "WARDMAST_INSTALL_ID_FILE" => "/nonexistent/id"})
      assert {:error, message} = PodMode.install_id()
      assert message =~ "WARDMAST_INSTALL_ID_FILE"
    end
  end

  test "update_refusal/0 says the image is the release" do
    assert PodMode.update_refusal() =~ "image is the release"
  end

  test "log_to_file?/0 is true outside pod mode and false inside (stdout only)" do
    with_env(%{})
    assert PodMode.log_to_file?()
    with_env(%{"WARDMAST_POD_MODE" => "1"})
    refute PodMode.log_to_file?()
  end

  test "pty_sessions_supported?/0 is true outside pod mode and false inside" do
    with_env(%{})
    assert PodMode.pty_sessions_supported?()
    with_env(%{"WARDMAST_POD_MODE" => "1"})
    refute PodMode.pty_sessions_supported?()
  end
end
