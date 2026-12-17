defmodule ArchetoCli.EscriptStampTest do
  @moduledoc """
  bd-59m96o: the `arb` escript records the Erlang/OTP release it was compiled
  on in its comment line (`%% arb-otp=29`). A BEAM file loads only on that
  release or a newer one, so the server reads the stamp to give worker images a
  runtime arb can load (`Archeto.Worker.ArbCli.built_otp/1`), and the launcher
  that runs arb inside a container reads it to refuse an older Erlang clearly.
  """
  use ExUnit.Case, async: true

  test "the escript is named `archeto` and its comment line carries the release it is compiled on" do
    assert Mix.Project.config()[:escript][:name] == "archeto"
    assert Mix.Project.config()[:escript][:comment] == "arb-otp=#{System.otp_release()}"
  end

  test "the release workflow builds and publishes `archeto`, plus the legacy `ward` and `arb` copies" do
    workflow_path = Path.expand("../../../../.github/workflows/release.yml", __DIR__)
    workflow = File.read!(workflow_path)

    assert workflow =~ "sha256sum apps/archeto_cli/archeto > archeto.sha256"
    assert workflow =~ "apps/archeto_cli/archeto"

    # Older CLIs look for `ward` (then `arb`) and install it under that name, so
    # both stay published as copies of the same escript for the shim window.
    assert workflow =~ "cp apps/archeto_cli/archeto ward"
    assert workflow =~ "sha256sum ward > ward.sha256"
    assert workflow =~ "cp apps/archeto_cli/archeto arb"
    refute workflow =~ "sha256sum apps/archeto_cli/arb"
  end
end
