# RW2 spike (bd-6tx1xv) U5 — NOT product code, never compiled by `mix`.
# A stand-in for the design's `Archeto.NodeAgent.Supervisor`: the only thing the
# patched `Archeto.Application` starts when `config :archeto, role: :agent`.
defmodule Archeto.NodeAgent.Supervisor do
  @moduledoc false
  use Supervisor

  def start_link(_), do: Supervisor.start_link(__MODULE__, [], name: __MODULE__)

  @impl true
  def init(_), do: Supervisor.init([Archeto.NodeAgent.Probe], strategy: :one_for_one)
end
