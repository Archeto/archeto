defmodule Archeto.ReviewGate do
  @moduledoc """
  Ash domain for durable, structured `Archeto.Worker.ReviewGate` round outcomes
  (bd-aqyjuc), and the coordinator's recorded answer when a gate escalates
  (bd-4qjl0q).

  See `Archeto.ReviewGate.Round` and `Archeto.ReviewGate.Resolution` for the
  schemas and rationale.
  """

  use Ash.Domain

  resources do
    resource Archeto.ReviewGate.Round
    resource Archeto.ReviewGate.Resolution
  end
end
