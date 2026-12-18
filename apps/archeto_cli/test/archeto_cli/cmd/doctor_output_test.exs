defmodule ArchetoCli.Cmd.Doctor.OutputTest do
  use ExUnit.Case, async: true

  alias ArchetoCli.Cmd.Doctor.{Checks, Formatter}
  alias ArchetoCli.Cmd.Doctor.Checks.Result

  import ExUnit.CaptureIO

  test "restart hint is launchd on macOS and systemd elsewhere" do
    assert Checks.restart_hint({:unix, :darwin}, :archeto) =~
             "launchctl kickstart gui/$(id -u)/com.archeto.server"

    refute Checks.restart_hint({:unix, :darwin}, :archeto) =~ "systemctl"

    assert Checks.restart_hint({:unix, :linux}, :archeto) =~
             "systemctl --user start archeto.service"
  end

  # #1516 class: the hint names the unit / job that is installed (R5 renamed
  # them; an install the migrate script has not moved keeps the Wardmast names),
  # never a unit that does not exist (it used to say `start arbiter`).
  test "restart hint names the installed generation's unit, job and start script" do
    linux = Checks.restart_hint({:unix, :linux}, :wardmast)
    assert linux =~ "systemctl --user start wardmast.service"
    assert linux =~ "<data-home>/current/bin/wardmast start"
    refute linux =~ "start arbiter"

    assert Checks.restart_hint({:unix, :linux}, :archeto) =~
             "<data-home>/current/bin/archeto start"

    assert Checks.restart_hint({:unix, :darwin}, :wardmast) =~
             "launchctl kickstart gui/$(id -u)/com.wardmast.server"
  end

  test "text output is not HTML-escaped and uses the ward name" do
    results = [
      %Result{
        id: "a",
        group: :auth,
        name: "x",
        status: :warn,
        detail: "d",
        hint: "run `<data-home>/current/bin/wardmast start`"
      }
    ]

    out = capture_io(fn -> Formatter.emit_text(results) end)
    assert out =~ "auth & providers"
    assert out =~ "<data-home>/current/bin/wardmast start"
    refute out =~ "&amp;"
    refute out =~ "&lt;"
    assert out =~ "archeto server doctor"
    refute out =~ "arb doctor"
  end
end
