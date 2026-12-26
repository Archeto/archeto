defmodule Archeto.Worker.ReviewGate.ScreenshotAlertTest do
  use Archeto.DataCase, async: true

  alias Archeto.Alerts
  alias Archeto.Screenshots.Capture.Failure
  alias Archeto.Worker.ReviewGate.ScreenshotAlert

  @output """
  Compiling 628 files (.ex)
  Generated tonic app
  Running TonicWeb.Endpoint with Bandit failed, port 32790 already in use
  ** (Mix) Could not start application tonic: :eaddrinuse
  [info] shutting down
  """

  defp raise_with(failure) do
    state = %{task_id: "bd-x", repo: "tonic", workspace_id: nil}
    :ok = ScreenshotAlert.raise_failure(state, failure)
    [alert] = Alerts.active(kind: ScreenshotAlert.kind())
    alert
  end

  test "boot_failed subject names the last error line, not the first output line" do
    failure =
      Failure.new(:boot_failed, "the app failed to boot (boot): " <> @output,
        role: "after",
        detail: %{phase: :boot, output: @output}
      )

    alert = raise_with(failure)
    assert alert.subject =~ "(boot_failed)"
    assert alert.subject =~ "** (Mix) Could not start application tonic: :eaddrinuse"
    refute alert.subject =~ "Compiling"
  end

  test "boot_failed without any error line keeps the plain subject" do
    failure =
      Failure.new(:boot_failed, "boot",
        role: "after",
        detail: %{phase: :boot, output: "Compiling 1 file\nok"}
      )

    assert raise_with(failure).subject == "UI screenshot capture failing for tonic (boot_failed)"
  end

  test "app_not_ready names server_log error line in subject and is cleared by clear/1" do
    failure =
      Failure.new(
        :app_not_ready,
        "the app is not ready at the head, before its first shot: closed",
        role: "after",
        server_log: "starting\n** (Mix) Could not start application tonic: :eaddrinuse\n"
      )

    alert = raise_with(failure)
    assert alert.subject =~ "(app_not_ready)"
    assert alert.subject =~ "** (Mix) Could not start application tonic: :eaddrinuse"

    :ok = ScreenshotAlert.clear(%{task_id: "bd-x", repo: "tonic", workspace_id: nil})
    assert Alerts.active(kind: ScreenshotAlert.kind()) == []
  end

  # bd-bimkot: a capture the gate could not attempt raises its alert under its own cause; a
  # capture that later works for the repo must end it like any other cause.
  test "config_invalid and no_checkout alerts are cleared by a capture that works" do
    state = %{task_id: "bd-x", repo: "tonic", workspace_id: nil}

    :ok =
      ScreenshotAlert.raise_failure(
        state,
        Failure.new(:config_invalid, "the screenshots config for tonic does not validate")
      )

    :ok = ScreenshotAlert.raise_failure(state, Failure.new(:no_checkout, "no worktree"))

    subjects = Enum.map(Alerts.active(kind: ScreenshotAlert.kind()), & &1.subject)
    assert Enum.any?(subjects, &(&1 =~ "(config_invalid)"))
    assert Enum.any?(subjects, &(&1 =~ "(no_checkout)"))

    :ok = ScreenshotAlert.clear(state)
    assert Alerts.active(kind: ScreenshotAlert.kind()) == []
  end

  test "shot_failed with server_log host probe or error names it in the subject" do
    failure =
      Failure.new(:shot_failed, "home: page.goto: net::ERR_EMPTY_RESPONSE",
        role: "before",
        detail: "page.goto: net::ERR_EMPTY_RESPONSE",
        server_log: "info ok\n--- host probe ---\nhost probe GET /: connection refused"
      )

    alert = raise_with(failure)
    assert alert.subject =~ "(shot_failed)"
    assert alert.subject =~ "connection refused"
  end

  test "boot_failed subject picks exception line over stacktrace frames referencing error.ex" do
    log = """
    05:23:20.252 [error] ** (Ash.Error.Framework.PendingCodegen) Pending Code Generation Detected for 2 files
        (plug 1.16.0) lib/plug/error.ex:12: Plug.Error.call/2
        (stdlib 8.1) proc_lib.erl:333: :proc_lib.init_p_do_apply/3
    """

    failure =
      Failure.new(:boot_failed, "the app failed to boot at the merge-base (ready): status 500",
        role: "before",
        detail: %{phase: :ready, output: log},
        server_log: log
      )

    alert = raise_with(failure)
    assert alert.subject =~ "PendingCodegen"
    refute alert.subject =~ "lib/plug/error.ex"
  end

  # bd-vfpug2: a step that fails on a removed route's base is filed under its own cause.
  test "a step_failed alert is cleared by a capture that works" do
    failure = Failure.new(:step_failed, "gone: step 1 failed (at the merge-base)", role: "before")
    assert raise_with(failure).subject =~ "(step_failed)"

    :ok = ScreenshotAlert.clear(%{task_id: "bd-x", repo: "tonic", workspace_id: nil})
    assert Alerts.active(kind: ScreenshotAlert.kind()) == []
  end
end
