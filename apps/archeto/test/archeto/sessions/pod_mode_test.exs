defmodule Archeto.Sessions.PodModeTest do
  use ExUnit.Case, async: true

  alias Archeto.Accounts.LoginRunner
  alias Archeto.Sessions.PodMode

  test "coordinator sessions are supported on the SQLite (single-host) flavour" do
    refute PodMode.unsupported?(:sqlite)
    assert PodMode.message(:sqlite) == nil
  end

  test "coordinator sessions are unsupported on the Postgres (server pod) flavour" do
    assert PodMode.unsupported?(:postgres)
    assert PodMode.message(:postgres) =~ "coordinator sessions"
    assert PodMode.message(:postgres) =~ "not supported"
  end

  test "tmux diagnosis carries the pod-mode flag and message" do
    d = LoginRunner.tmux_diagnosis(find_executable: fn _ -> nil end, flavour: :postgres)
    assert d.pod_mode == true
    assert d.coordinator_sessions =~ "not supported"

    d = LoginRunner.tmux_diagnosis(find_executable: fn _ -> nil end, flavour: :sqlite)
    assert d.pod_mode == false
    refute Map.has_key?(d, :coordinator_sessions)
  end
end
