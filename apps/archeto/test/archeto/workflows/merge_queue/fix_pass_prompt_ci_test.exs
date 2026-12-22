defmodule Archeto.Workflows.MergeQueue.FixPassPromptCiTest do
  use ExUnit.Case, async: true

  alias Archeto.Tasks.Issue
  alias Archeto.Workflows.MergeQueue.FixPassDispatcher

  defp prompt(checks) do
    FixPassDispatcher.prompt_for(%{
      task: %Issue{id: "bd-fixture"},
      branch: "feature/fixture",
      target_branch: "main",
      checks: checks
    })
  end

  test "the briefing states the final CI status, failing jobs, excerpt and full-log path" do
    text =
      prompt([
        %{name: "mix test", summary: "1) test boom (Foo)", log_path: "/var/ci/job-9.log"},
        %{name: "format", summary: ""}
      ])

    assert text =~ "Final CI status: FAILED (failing jobs: mix test, format)"
    assert text =~ "1) test boom (Foo)"
    assert text =~ "full log: /var/ci/job-9.log"
  end

  test "the briefing carries the deterministic CI triage evidence (#1144)" do
    text =
      FixPassDispatcher.prompt_for(%{
        task: %Issue{id: "bd-fixture"},
        branch: "feature/fixture",
        target_branch: "main",
        checks: [%{name: "mix test", summary: "x"}],
        triage:
          "CI triage: needs_agent - 1 of 1 failing job(s) touch the diff\n  - mix test: touches_diff"
      })

    assert text =~ "Archeto's CI triage"
    assert text =~ "CI triage: needs_agent"
    assert text =~ "mix test: touches_diff"
  end

  test "no triage section when the Watchdog passed none" do
    refute prompt([%{name: "mix test", summary: "x"}]) =~ "Archeto's CI triage"
  end

  test "the briefing forbids polling
 CI and says Archeto re-runs and watches it" do
    text = prompt([%{name: "mix test", summary: "x"}])

    assert text =~ "Do NOT poll CI"
    assert text =~ "gh run watch"
    assert text =~ "Archeto re-runs and watches CI"
  end

  # bd-614852: `mix dialyzer` builds a PLT that does not fit a cluster pod's
  # memory cap (two passes were OOM-killed), so the briefing steers around it.
  describe "a dialyzer failure" do
    @audit "mix audit (credo, sobelow, dialyzer)"
    @warning "2026-12-22T02:00:00.0000000Z apps/archeto/lib/archeto/foo.ex:12:invalid_contract"
    @note "Do NOT run `mix dialyzer` or `mix audit`"

    defp pod_prompt(checks, cluster? \\ true) do
      FixPassDispatcher.prompt_for(%{
        task: %Issue{id: "bd-fixture"},
        branch: "feature/fixture",
        target_branch: "main",
        checks: checks,
        cluster_pod?: cluster?
      })
    end

    test "tells a cluster-placed worker to fix it by reading and leave CI to confirm" do
      text = pod_prompt([%{name: @audit, summary: @warning}])

      assert text =~ @note
      assert text =~ "reading the code"
      assert text =~ "CI's `mix audit`"
    end

    test "is recognised in the saved full log when the excerpt dropped it" do
      path = Path.join(System.tmp_dir!(), "ci-log-#{System.unique_integer([:positive])}.log")
      File.write!(path, "Starting Dialyzer\n\e[33mdone (warnings were emitted)\e[0m\n")
      on_exit(fn -> File.rm(path) end)

      assert pod_prompt([%{name: "audit", summary: "exit 2", log_path: path}]) =~ @note
    end

    test "is assumed from the check name when there is no log to judge from" do
      assert pod_prompt([%{name: @audit, summary: ""}]) =~ @note
    end

    test "is not assumed from the check name when the log shows another failure" do
      refute pod_prompt([%{name: @audit, summary: "lib/foo.ex:3:5 [R] credo issue"}]) =~ @note
    end

    test "no note for other failures in a cluster pod" do
      refute pod_prompt([%{name: "mix test", summary: "1) test boom (Foo)"}]) =~ @note
    end

    test "no note outside a cluster pod" do
      refute pod_prompt([%{name: @audit, summary: @warning}], false) =~ @note
      refute prompt([%{name: @audit, summary: @warning}]) =~ @note
    end
  end
end
