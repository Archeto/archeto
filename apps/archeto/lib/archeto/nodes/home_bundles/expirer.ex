defmodule Archeto.Nodes.HomeBundles.Expirer do
  @moduledoc """
  Runs `Archeto.Nodes.HomeBundles.expire/1` on a timer (K8S-12): a ticket's home-clone
  bundles are deleted once it has been closed for the grace period, and a deleted
  ticket's at once. Primary-only: a duplicate boot leaves the store to the live
  instance.

  Via `config :archeto, :home_bundles_expirer`:

    * `:enabled`: master switch (default `true`; `false` in test, where tests call
      `HomeBundles.expire/1` directly).
    * `:interval_ms`: cadence (default one hour). The first run is one interval after
      boot, off the boot path.
  """

  use GenServer

  require Logger

  alias Archeto.Nodes.HomeBundles

  @default_interval_ms 60 * 60_000

  @doc false
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc "Expire now, on the server, and return what `HomeBundles.expire/1` returned."
  @spec expire_now(GenServer.server()) :: {:ok, [String.t()]} | {:error, term()}
  def expire_now(server \\ __MODULE__), do: GenServer.call(server, :expire_now, 120_000)

  @impl true
  def init(opts) do
    state = %{
      enabled: opt(opts, :enabled, true),
      interval_ms: opt(opts, :interval_ms, @default_interval_ms),
      expire_opts: Keyword.get(opts, :expire_opts, [])
    }

    if state.enabled, do: schedule(state.interval_ms)
    {:ok, state}
  end

  @impl true
  def handle_info(:expire, state) do
    if Archeto.SingleInstance.primary?(), do: safe_expire(state)
    schedule(state.interval_ms)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def handle_call(:expire_now, _from, state), do: {:reply, safe_expire(state), state}

  defp safe_expire(state) do
    case HomeBundles.expire(state.expire_opts) do
      {:ok, _} = ok ->
        ok

      {:error, reason} = error ->
        Logger.warning("HomeBundles.Expirer: could not list the object store: #{inspect(reason)}")
        error
    end
  rescue
    e ->
      Logger.warning("HomeBundles.Expirer: expiry failed: #{Exception.message(e)}")
      {:error, {:raised, Exception.message(e)}}
  end

  defp schedule(ms), do: Process.send_after(self(), :expire, ms)

  defp opt(opts, key, default) do
    case Keyword.fetch(opts, key) do
      {:ok, value} ->
        value

      :error ->
        :archeto
        |> Application.get_env(:home_bundles_expirer, [])
        |> Keyword.get(key, default)
    end
  end
end
