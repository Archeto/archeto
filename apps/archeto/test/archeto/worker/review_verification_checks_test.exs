defmodule Archeto.Worker.ReviewVerificationChecksTest do
  @moduledoc """
  bd-mag0uy: a PARTIAL that is only about not repeating acceptance checks which
  already ran is not a verification gap.
  """
  use ExUnit.Case, async: true

  alias Archeto.Worker.ReviewVerification

  @commands ["mix test test/auth/refresh_test.exs:42", "make check"]

  defp only?(reason),
    do:
      ReviewVerification.partial_only_checks_rerun?(
        "VERIFICATION: PARTIAL — #{reason}",
        @commands
      )

  for reason <- [
        "did not re-run the acceptance checks",
        "I did not repeat the acceptance check commands, which already ran",
        "did not rerun `mix test test/auth/refresh_test.exs:42`",
        "make check not repeated; it already ran at abc123",
        "did not run the commands; they already ran at the head"
      ] do
    test "covers: #{reason}" do
      assert only?(unquote(reason))
    end
  end

  for reason <- [
        "",
        "did not run the test suite",
        "did not re-run the acceptance checks or the full test suite",
        "did not re-run the acceptance checks; could not verify finding F1.1",
        "did not re-run the checks and did not read the diff",
        "the acceptance checks timed out",
        "did not check the second criterion"
      ] do
    test "does not cover: #{inspect(reason)}" do
      refute only?(unquote(reason))
    end
  end

  test "every PARTIAL line has to be about the checks" do
    text = """
    VERIFICATION: PARTIAL — did not re-run the acceptance checks
    VERIFICATION: PARTIAL — did not read the migration
    """

    refute ReviewVerification.partial_only_checks_rerun?(text, @commands)
    refute ReviewVerification.partial_only_checks_rerun?("VERIFICATION: FULL", @commands)
  end

  test "a quoted command that did not run is a gap, even one that extends a command that did" do
    not_run = ["make check-e2e", "npm test"]

    for reason <- [
          "did not run `npm test`",
          "did not run `make check-e2e`",
          "did not re-run the acceptance checks or `npm test`"
        ] do
      refute ReviewVerification.partial_only_checks_rerun?(
               "VERIFICATION: PARTIAL — #{reason}",
               @commands,
               not_run
             ),
             reason
    end

    assert ReviewVerification.partial_only_checks_rerun?(
             "VERIFICATION: PARTIAL — did not rerun `make check`",
             @commands,
             not_run
           )
  end

  test "covers nothing when no command ran" do
    refute ReviewVerification.partial_only_checks_rerun?(
             "VERIFICATION: PARTIAL — did not re-run the acceptance checks",
             []
           )
  end
end
