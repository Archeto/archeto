defmodule Archeto.Tasks.Errors.AcceptanceCheckRefused do
  @moduledoc """
  A write of `acceptance_checks` / `acceptance_checks_path` that would be ignored
  rather than run (bd-mag0uy). `reason` is:

    * `:review_not_required` — commands run in the ReviewGate and nowhere else,
      and the ticket's workspace does not require review;
    * `:human_not_supported` — `human: true` items are not implemented yet.
  """

  use Splode.Error, fields: [:field, :reason], class: :invalid

  def message(%{reason: :review_not_required}) do
    "acceptance check commands run only in the ReviewGate, and this workspace does not " <>
      "require review (`review.required`): they would never run"
  end

  def message(%{reason: :human_not_supported}) do
    "`human: true` acceptance items are not supported yet: nothing would hold the merge " <>
      "for the person"
  end
end
