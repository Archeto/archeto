defmodule Archeto.Workflows.CIFailureFollowUpTest do
  use ExUnit.Case, async: true

  alias Archeto.Workflows.CIFailureFollowUp

  @note "do not run `mix dialyzer` or `mix audit`"

  # bd-614852: the follow-up is written before its run is placed, so the note is
  # conditional on where the reader finds itself.
  test "a dialyzer failure says it is CI-only in a cluster pod" do
    text =
      CIFailureFollowUp.instructions(["mix audit"], [
        %{name: "mix audit", summary: "lib/foo.ex:12:invalid_contract"}
      ])

    assert text =~ "cluster pod"
    assert text =~ @note
  end

  test "other failures carry no dialyzer note" do
    text =
      CIFailureFollowUp.instructions(["mix test"], [%{name: "mix test", summary: "1) test x"}])

    refute text =~ @note
  end
end
