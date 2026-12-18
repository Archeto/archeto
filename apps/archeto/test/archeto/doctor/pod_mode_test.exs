defmodule Archeto.Doctor.PodModeTest do
  use ExUnit.Case, async: false

  alias Archeto.Doctor.PodMode, as: Doctor
  alias Archeto.PodMode

  setup do
    prior = Application.get_env(:archeto, PodMode)

    on_exit(fn ->
      if prior,
        do: Application.put_env(:archeto, PodMode, prior),
        else: Application.delete_env(:archeto, PodMode)
    end)

    :ok
  end

  defp check(report, id), do: Enum.find(report.checks, &(&1.id == id))

  test "outside pod mode the report is empty: nothing to say" do
    Application.put_env(:archeto, PodMode, enabled: false)
    assert %{enabled: false, checks: []} = Doctor.report(capture_status: fn -> :ok end)
  end

  describe "in pod mode" do
    setup do
      Application.put_env(:archeto, PodMode, enabled: true, env: %{})
      :ok
    end

    test "screenshots: ok when the capture sandbox works" do
      report = Doctor.report(capture_status: fn -> :ok end)
      assert %{enabled: true} = report
      assert %{status: "ok"} = check(report, "screenshots")
    end

    test "screenshots: a sandbox the pod cannot provide is reported with the reason and a fix" do
      report =
        Doctor.report(capture_status: fn -> {:error, {:tool_not_found, "bwrap", nil}} end)

      assert %{status: "warn", detail: detail, hint: hint} = check(report, "screenshots")
      assert detail =~ "bubblewrap (bwrap) is not installed"
      assert detail =~ "refused"
      assert hint =~ "user namespaces"
    end

    test "screenshots: a probe that raises is reported, not propagated" do
      report = Doctor.report(capture_status: fn -> raise "boom" end)
      assert %{status: "warn", detail: detail} = check(report, "screenshots")
      assert detail =~ "boom"
    end

    test "pty_sessions: always a warning that coordinator PTY sessions are unsupported" do
      report = Doctor.report(capture_status: fn -> :ok end)
      assert %{status: "warn", detail: detail} = check(report, "pty_sessions")
      assert detail =~ "unsupported"
    end

    test "install_id: ok when configured, a warning when it falls back to the volume" do
      Application.put_env(:archeto, PodMode,
        enabled: true,
        env: %{"WARDMAST_INSTALL_ID" => "abcdefghij0123456789"}
      )

      assert %{status: "ok"} = check(Doctor.report(capture_status: fn -> :ok end), "install_id")

      Application.put_env(:archeto, PodMode, enabled: true, env: %{})

      assert %{status: "warn", hint: hint} =
               check(Doctor.report(capture_status: fn -> :ok end), "install_id")

      assert hint =~ "WARDMAST_INSTALL_ID"
    end

    test "install_id: a malformed one fails" do
      Application.put_env(:archeto, PodMode,
        enabled: true,
        env: %{"WARDMAST_INSTALL_ID" => "BAD"}
      )

      assert %{status: "fail"} = check(Doctor.report(capture_status: fn -> :ok end), "install_id")
    end
  end
end
