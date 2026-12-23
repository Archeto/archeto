defmodule Archeto.Worker.OfflineCommand.Doctor do
  @moduledoc """
  Whether `Archeto.Worker.OfflineCommand` works here (bd-766yji), for
  `arb server doctor`: the host jail by running `true` in it, podman by its
  readiness (no image is run), and each online node by what it reports.
  """

  alias Archeto.Nodes.Overview
  alias Archeto.Worker.{Container, Jail, OfflineCommand, RunTmp}
  alias Archeto.Worker.OfflineCommand.Remote

  @type backend :: %{
          required(:available) => boolean(),
          optional(:message) => String.t(),
          optional(:fix) => String.t() | nil
        }

  @doc "Options: `:hide_repos` (as `Jail.wrap/2`) and `:nodes` (placement rows)."
  @spec report(keyword()) :: %{host: backend(), podman: backend(), nodes: [map()]}
  def report(opts \\ []) do
    %{host: host(opts), podman: podman(), nodes: nodes(opts)}
  end

  defp host(opts) do
    case RunTmp.create("offline-doctor") do
      {:ok, dir} ->
        try do
          %{checkout: dir, command: "true", timeout_s: 10, placement: :host}
          |> OfflineCommand.run(Keyword.take(opts, [:hide_repos]))
          |> host_answer()
        after
          RunTmp.remove(dir)
        end

      {:error, reason} ->
        %{available: false, message: "no temp directory: #{inspect(reason)}"}
    end
  end

  defp host_answer({:ok, %{exit_status: 0}}), do: %{available: true}

  defp host_answer({:ok, %{exit_status: status, output: output}}) do
    %{available: false, message: "`true` exited #{status} in the sandbox: #{output}"}
  end

  defp host_answer({:unavailable, :no_sandbox}) do
    case Jail.diagnose() do
      %{message: message, fix: fix} ->
        %{available: false, message: message, fix: fix}

      nil ->
        %{
          available: false,
          message: "bubblewrap works here but could not start the offline sandbox",
          fix: "Check that unprivileged network namespaces are allowed (bwrap --unshare-net)."
        }
    end
  end

  defp host_answer({:unavailable, reason}),
    do: %{available: false, message: "the sandbox could not be set up: #{inspect(reason)}"}

  defp podman do
    case Container.status() do
      :ok -> %{available: true}
      {:error, reason} -> %{available: false, message: podman_message(reason)}
    end
  end

  defp podman_message({:podman_not_ready, [_ | _] = checks}),
    do: Enum.map_join(checks, "; ", & &1.detail)

  defp podman_message(:disabled_by_config), do: "disabled by configuration"
  defp podman_message(reason), do: inspect(reason)

  defp nodes(opts) do
    opts
    |> Keyword.get_lazy(:nodes, &Overview.node_rows/0)
    |> Enum.filter(&(&1.state == :online))
    |> Enum.map(fn row ->
      reason = Remote.refusal(row)

      %{
        name: row.name,
        kind: to_string(row.kind),
        available: is_nil(reason),
        reason: reason && Atom.to_string(reason)
      }
    end)
  end
end
