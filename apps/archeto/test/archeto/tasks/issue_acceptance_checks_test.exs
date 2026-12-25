defmodule Archeto.Tasks.IssueAcceptanceChecksTest do
  @moduledoc """
  bd-mag0uy: `issues.acceptance_checks` / `acceptance_checks_path` — what a write
  accepts, and the promotion gate.
  """
  use Archeto.DataCase, async: false

  alias Archeto.Tasks.Errors.AcceptanceCheckRefused
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.Workspace

  @command %{"id" => "a", "text" => "t", "verify" => %{"command" => "true"}}

  setup do
    %{reviewed: workspace!(%{"review" => %{"required" => true}}), unreviewed: workspace!(%{})}
  end

  defp workspace!(config) do
    n = System.unique_integer([:positive])
    Ash.create!(Workspace, %{name: "ac-#{n}", prefix: "ac#{n}", config: config})
  end

  defp issue!(ws, attrs \\ %{}),
    do: Ash.create!(Issue, Map.merge(%{title: "t", workspace_id: ws.id}, attrs))

  defp refusal(%Ash.Error.Invalid{errors: errors}),
    do: Enum.find(errors, &match?(%AcceptanceCheckRefused{}, &1))

  test "a ticket has no checks by default", %{reviewed: ws} do
    issue = issue!(ws)
    assert issue.acceptance_checks == nil
    assert issue.acceptance_checks_path == nil
    assert issue.acceptance_append_only == false
  end

  test "items and the path are normalised on create and update", %{reviewed: ws} do
    issue =
      issue!(ws, %{
        acceptance_checks: [%{id: "a", text: "t", verify: %{command: "true"}}],
        acceptance_checks_path: "./plans/checks.json",
        acceptance_append_only: true
      })

    assert [%{"id" => "a", "verify" => %{"command" => "true", "cwd" => "."}}] =
             issue.acceptance_checks

    assert issue.acceptance_checks_path == "plans/checks.json"
    assert issue.acceptance_append_only

    cleared = Ash.update!(issue, %{acceptance_checks: [], acceptance_checks_path: ""})
    assert cleared.acceptance_checks == nil
    assert cleared.acceptance_checks_path == nil
  end

  test "an invalid item or path is refused", %{reviewed: ws} do
    assert {:error, error} =
             Ash.create(Issue, %{
               title: "t",
               workspace_id: ws.id,
               acceptance_checks: [%{"id" => "a"}]
             })

    assert Exception.message(error) =~ "text"

    assert {:error, error} =
             Ash.update(issue!(ws), %{acceptance_checks_path: "../x.json"})

    assert Exception.message(error) =~ "inside the repository"
  end

  test "human items are refused until B2", %{reviewed: ws} do
    assert {:error, error} =
             Ash.update(issue!(ws), %{
               acceptance_checks: [%{"id" => "h", "text" => "look", "human" => true}]
             })

    assert %{reason: :human_not_supported} = refusal(error)
    assert Exception.message(error) =~ "human"
  end

  test "a command or a checks file is refused without review", %{unreviewed: ws} do
    for attrs <- [%{acceptance_checks: [@command]}, %{acceptance_checks_path: "checks.json"}] do
      assert {:error, error} = Ash.update(issue!(ws), attrs)
      assert %{reason: :review_not_required} = refusal(error)

      assert {:error, error} =
               Ash.create(Issue, Map.merge(%{title: "t", workspace_id: ws.id}, attrs))

      assert %{reason: :review_not_required} = refusal(error)
    end
  end

  test "prose items are accepted without review, and clearing always is", %{
    reviewed: ws,
    unreviewed: off
  } do
    assert [%{"id" => "p"}] =
             issue!(off, %{acceptance_checks: [%{"id" => "p", "text" => "prose"}]}).acceptance_checks

    issue = issue!(ws, %{acceptance_checks: [@command]})

    Ash.update!(ws, %{config: %{}})
    assert Ash.update!(issue, %{acceptance_checks: nil}).acceptance_checks == nil
  end

  test "other fields stay writable after review is turned off", %{reviewed: ws} do
    issue = issue!(ws, %{acceptance_checks: [@command]})
    Ash.update!(ws, %{config: %{}})

    assert Ash.update!(issue, %{notes: "n"}).notes == "n"
  end

  describe "the promotion gate" do
    for {name, attrs} <- [
          items: %{acceptance_checks: [%{"id" => "a", "text" => "t"}]},
          path: %{acceptance_checks_path: "checks.json"}
        ] do
      test "is satisfied by the #{name} with blank markdown acceptance", %{reviewed: ws} do
        issue = issue!(ws, Map.merge(%{issue_type: :feature}, unquote(Macro.escape(attrs))))

        assert Ash.update!(issue, %{}, action: :promote_to_ready).state == :queued
      end
    end

    test "still refuses a ticket with neither", %{reviewed: ws} do
      issue = issue!(ws, %{issue_type: :feature})
      assert {:error, _} = Ash.update(issue, %{}, action: :promote_to_ready)
    end
  end
end
