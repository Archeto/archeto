defmodule Archeto.EnvServiceLinkTest do
  # Mutates the OS environment (and Logger capture), which is global.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Archeto.Env

  @vars ~w(ARCHETO_PORT WARDMAST_PORT ARCHETO_SERVICE_HOST WARDMAST_SERVICE_HOST)

  setup do
    saved = Map.new(@vars, &{&1, System.get_env(&1)})
    Enum.each(@vars, &System.delete_env/1)
    Env.reset_warnings()

    on_exit(fn ->
      Enum.each(saved, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)
    end)
  end

  test "a service-link ARCHETO_PORT falls back to WARDMAST_PORT and warns" do
    System.put_env("ARCHETO_PORT", "tcp://10.0.0.1:4950")
    System.put_env("WARDMAST_PORT", "4950")

    log = capture_log(fn -> assert Env.port() == 4950 end)
    assert log =~ "ARCHETO_PORT looks like a Kubernetes service link"
  end

  test "warns once per variable" do
    System.put_env("ARCHETO_PORT", "udp://10.0.0.1:4950")
    System.put_env("WARDMAST_PORT", "4950")

    log =
      capture_log(fn ->
        Env.port()
        Env.port()
      end)

    assert length(String.split(log, "service link")) == 2
  end

  test "a service-link host with no other source is unset" do
    System.put_env("ARCHETO_SERVICE_HOST", "tcp://10.0.0.1")
    capture_log(fn -> assert Env.get("WARDMAST_SERVICE_HOST") == nil end)
  end

  test "a plain port in ARCHETO_PORT still wins" do
    System.put_env("ARCHETO_PORT", "5151")
    System.put_env("WARDMAST_PORT", "4950")
    assert Env.port() == 5151
  end
end
