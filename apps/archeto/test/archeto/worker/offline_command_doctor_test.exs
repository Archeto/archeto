defmodule Archeto.Worker.OfflineCommandDoctorTest do
  @moduledoc """
  bd-766yji: what `arb server doctor` is told about `OfflineCommand` on this
  host, on podman and on the connected nodes. `bwrap` is a stand-in.
  """

  # async: false — sets application env the runner reads.
  use ExUnit.Case, async: false

  alias Archeto.Test.OfflineFakes
  alias Archeto.Worker.OfflineCommand.Doctor

  @moduletag :linux

  setup do
    uniq = "#{System.pid()}-#{System.unique_integer([:positive])}"
    base = Path.join(Archeto.Config.Paths.scratch_root(), "offline-doctor-#{uniq}")
    File.mkdir_p!(base)

    keys = [:worker_jail_available, :worker_jail_bwrap, :worker_container_available]
    prev = Map.new(keys, &{&1, Application.fetch_env(:archeto, &1)})

    on_exit(fn ->
      for {key, value} <- prev do
        case value do
          {:ok, v} -> Application.put_env(:archeto, key, v)
          :error -> Application.delete_env(:archeto, key)
        end
      end

      File.rm_rf!(base)
    end)

    Application.put_env(:archeto, :worker_container_available, false)
    %{bin: Path.join(base, "bin")}
  end

  defp jail!(bin, fake) do
    Application.put_env(:archeto, :worker_jail_available, true)
    Application.put_env(:archeto, :worker_jail_bwrap, fake.(bin))
  end

  defp report(rows \\ []), do: Doctor.report(hide_repos: [], nodes: rows)

  test "the host answer comes from running a command in the sandbox", ctx do
    jail!(ctx.bin, &OfflineFakes.bwrap!/1)

    assert %{host: %{available: true}} = report()
    assert "true" in OfflineFakes.argv(Path.join(ctx.bin, "bwrap.argv"))
  end

  test "a sandbox that does not start is not available, whatever the probe said", ctx do
    jail!(ctx.bin, &OfflineFakes.broken_bwrap!/1)

    assert %{host: %{available: false, message: message}} = report()
    assert message =~ "could not"
  end

  test "without bubblewrap the host is not available and says why" do
    Application.put_env(:archeto, :worker_jail_available, false)

    assert %{host: %{available: false, message: message}} = report()
    assert is_binary(message) and message != ""
  end

  test "podman is reported from its readiness", ctx do
    jail!(ctx.bin, &OfflineFakes.bwrap!/1)
    assert %{podman: %{available: false, message: message}} = report()
    assert message =~ "disabled"

    Application.put_env(:archeto, :worker_container_available, true)
    assert %{podman: %{available: true}} = report()
  end

  test "each online node says whether it can take a run", ctx do
    jail!(ctx.bin, &OfflineFakes.bwrap!/1)

    row = fn name, overrides ->
      Map.merge(
        %{
          id: name,
          name: name,
          kind: :machine,
          state: :online,
          health: :ready,
          caps: %{"offline_command" => true}
        },
        overrides
      )
    end

    rows = [
      row.("box", %{}),
      row.("old", %{caps: %{}}),
      row.("open", %{kind: :cluster, degraded: ["netpol_unenforced"]}),
      row.("gone", %{state: :offline})
    ]

    assert %{
             nodes: [
               %{name: "box", kind: "machine", available: true, reason: nil},
               %{name: "old", available: false, reason: "node_lacks_offline_command"},
               %{name: "open", available: false, reason: "node_network_unenforced"}
             ]
           } = report(rows)
  end
end
