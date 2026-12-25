defmodule Archeto.Tasks.WorkspaceAcceptanceConfigTest do
  @moduledoc "bd-mag0uy: the `review.*` keys of the acceptance checks."
  use Archeto.DataCase, async: true

  alias Archeto.Tasks.Workspace

  defp create(review) do
    n = System.unique_integer([:positive])
    Ash.create(Workspace, %{name: "wac-#{n}", prefix: "wc#{n}", config: %{"review" => review}})
  end

  test "defaults" do
    {:ok, ws} = create(%{})

    assert Workspace.acceptance_check_config(ws) == %{
             verify_timeout_s: 120,
             verify_budget_s: 900,
             append_only: false,
             trust_branch_commands: false,
             short_circuit: true
           }

    assert Workspace.acceptance_check_config(nil).short_circuit
  end

  test "reads each key, stringified forms included" do
    {:ok, ws} =
      create(%{
        "acceptance_verify_timeout_s" => 30,
        "acceptance_verify_budget_s" => "1200",
        "acceptance_append_only" => true,
        "trust_branch_verify_commands" => "true",
        "short_circuit_failed_verify" => false
      })

    assert Workspace.acceptance_check_config(ws) == %{
             verify_timeout_s: 30,
             verify_budget_s: 1200,
             append_only: true,
             trust_branch_commands: true,
             short_circuit: false
           }
  end

  for {key, bad} <- [
        {"acceptance_verify_timeout_s", 601},
        {"acceptance_verify_timeout_s", 0},
        {"acceptance_verify_budget_s", -1},
        {"acceptance_append_only", "yes"},
        {"trust_branch_verify_commands", 1},
        {"short_circuit_failed_verify", "no"}
      ] do
    test "refuses #{key}: #{inspect(bad)}" do
      assert {:error, error} = create(%{unquote(key) => unquote(bad)})
      assert Exception.message(error) =~ "review.#{unquote(key)}"
    end
  end
end
