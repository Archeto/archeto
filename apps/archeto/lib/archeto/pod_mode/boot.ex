defmodule Archeto.PodMode.Boot do
  @moduledoc """
  Pod-mode work that runs once at boot, before any run (K8S-14, bd-7n30mb).

  `sweep_node_checkout/1` empties `<data home>/node-checkout`, the scratch the
  node-checkout endpoints stream seed and upload bundles into
  (`ArchetoWeb.NodeCheckoutController`). A run's own request deletes its file when it
  finishes; a pod killed mid-transfer leaves the file behind, and on a persistent
  volume it would stay there for good. Nothing in that directory outlives a request,
  so at boot all of it is stale.
  """

  require Logger

  alias Archeto.Nodes.Checkout

  @doc """
  The pod-mode boot work: `:skipped` outside pod mode; in it, `{:error, {:invalid_install_id,
  message}}` when the configured install id is malformed or unreadable (the boot stops: a
  fresh id would orphan the node containers), else the sweep and `:ok`.
  """
  @spec run(Path.t()) :: :ok | :skipped | {:error, {:invalid_install_id, String.t()}}
  def run(home \\ Archeto.Env.data_home()) do
    if Archeto.PodMode.enabled?() do
      case Archeto.PodMode.install_id() do
        {:error, message} ->
          {:error, {:invalid_install_id, message}}

        _ ->
          {:ok, removed} = sweep_node_checkout(home)

          if removed > 0,
            do: Logger.info("pod mode: swept #{removed} stale node-checkout entries")

          :ok
      end
    else
      :skipped
    end
  end

  @doc "Remove everything under the node-checkout scratch of `home`; `{:ok, entries_removed}`."
  @spec sweep_node_checkout(Path.t()) :: {:ok, non_neg_integer()}
  def sweep_node_checkout(home \\ Archeto.Env.data_home()) do
    dir = Checkout.scratch_dir(home)

    case File.ls(dir) do
      {:ok, entries} ->
        removed =
          Enum.count(entries, fn entry ->
            match?({:ok, _}, File.rm_rf(Path.join(dir, entry)))
          end)

        {:ok, removed}

      {:error, _} ->
        {:ok, 0}
    end
  end
end
