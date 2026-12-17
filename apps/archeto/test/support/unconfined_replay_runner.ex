defmodule Archeto.Test.UnconfinedReplayRunner do
  @moduledoc """
  An `Archeto.Loop.Replay.Runner` that cannot confine the scoring reviewer
  (bd-c7lx65): `layout/2` refuses the `:review` side, as
  `Archeto.Loop.Replay.CliRunner` refuses a model it would run unjailed on the
  host. It sends the calling (test) process each spec it is asked about.
  """

  @behaviour Archeto.Loop.Replay.Runner

  @impl true
  def layout(role, spec) do
    send(self(), {:layout, role, spec})

    if role == :review,
      do: {:error, {:unconfined, :review, spec.provider}},
      else: {:ok, :sandbox}
  end

  @impl true
  def run(_role, _spec), do: {:error, :never_reached}
end
