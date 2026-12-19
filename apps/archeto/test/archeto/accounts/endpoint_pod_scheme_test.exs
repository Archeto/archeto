defmodule Archeto.Accounts.EndpointPodSchemeTest do
  # Flips the global `Archeto.PodMode` config, so it is not async.
  use ExUnit.Case, async: false

  alias Archeto.Accounts.Endpoint
  alias Archeto.PodMode

  setup do
    prior = Application.get_env(:archeto, PodMode)

    on_exit(fn ->
      if prior,
        do: Application.put_env(:archeto, PodMode, prior),
        else: Application.delete_env(:archeto, PodMode)
    end)
  end

  @http %{"kind" => "custom_base_url", "base_url" => "http://llm.corp.example/anthropic"}

  test "pod mode refuses an http:// custom_base_url with a clear message" do
    Application.put_env(:archeto, PodMode, enabled: true)

    assert {:error, {:invalid_endpoint_config, msg}} = Endpoint.validate_config(@http)
    assert msg =~ "https://"
    assert msg =~ "CONNECT"
  end

  test "pod mode accepts https://" do
    Application.put_env(:archeto, PodMode, enabled: true)

    assert {:ok, _} =
             Endpoint.validate_config(%{@http | "base_url" => "https://llm.corp.example"})
  end

  test "outside pod mode http:// is still accepted" do
    Application.put_env(:archeto, PodMode, enabled: false)
    assert {:ok, _} = Endpoint.validate_config(@http)
  end
end
