defmodule Archeto.Worker.AcceptanceChecksTest do
  @moduledoc """
  bd-mag0uy: which check items run at a head, what each result says, and what
  they add up to. The repository is real; the command runner is a stand-in.
  """
  use ExUnit.Case, async: true

  alias Archeto.Test.GitFixture
  alias Archeto.Worker.AcceptanceChecks

  import Archeto.Test.GitFixture, only: [git!: 2]

  setup do
    %{origin: origin, clone: clone} =
      GitFixture.origin_and_clone(%{
        "checks.json" => json([item("base", "mix test test/a_test.exs:3")]),
        "test/a_test.exs" => "a\n",
        "test/b_test.exs" => "b\n",
        "lib/code.ex" => "code\n",
        "scripts/check.sh" => "#!/bin/sh\n",
        "Makefile" => "check:\n"
      })

    git!(clone, ["checkout", "-q", "-b", "feature/x"])
    {:ok, origin: origin, clone: clone}
  end

  defp item(id, command, extra \\ %{}) do
    Map.merge(
      %{"id" => id, "text" => "text of #{id}", "verify" => %{"command" => command}},
      extra
    )
  end

  defp json(items), do: Jason.encode!(items)

  defp commit!(clone, files) do
    GitFixture.commit!(clone, files, "c")
    head(clone)
  end

  defp head(clone), do: String.trim(git!(clone, ["rev-parse", "HEAD"]))

  defp plan(attrs) do
    {:ok, items} = Archeto.Tasks.AcceptanceItems.normalize(Map.get(attrs, :items))

    %{
      items: items || [],
      path: Map.get(attrs, :path),
      append_only: Map.get(attrs, :append_only, false),
      trust_branch_commands: Map.get(attrs, :trust, false),
      default_timeout_s: Map.get(attrs, :timeout_s, 120),
      budget_s: Map.get(attrs, :budget_s, 900),
      short_circuit: true
    }
  end

  # Answers by command; a list is consumed one call at a time. Every request is
  # sent to the test.
  defp runner(answers \\ %{}) do
    test = self()
    {:ok, agent} = Agent.start_link(fn -> answers end)

    fn request, _opts ->
      send(test, {:ran, request})

      Agent.get_and_update(agent, fn answers ->
        case Map.get(answers, request.command, ok()) do
          [one] -> {one, answers}
          [first | rest] -> {first, Map.put(answers, request.command, rest)}
          one -> {one, answers}
        end
      end)
    end
  end

  defp ok(status \\ 0, output \\ "fine", extra \\ %{}) do
    {:ok,
     Map.merge(
       %{exit_status: status, output: output, duration_ms: 10, timed_out?: false},
       extra
     )}
  end

  defp timed_out, do: ok(124, "slow", %{timed_out?: true, duration_ms: 1_000})

  defp ctx(clone, runner) do
    %{
      checkout: clone,
      head_sha: head(clone),
      target_branch: "main",
      placement: :host,
      workspace: nil,
      repo: "app",
      task_id: "bd-x",
      runner: runner
    }
  end

  defp run!(plan, clone, runner) do
    assert {:ok, outcome} = plan |> AcceptanceChecks.run(ctx(clone, runner))
    outcome
  end

  defp result(outcome, id, source \\ "ticket"),
    do: Enum.find(outcome.items, &(&1["id"] == id and &1["source"] == source))

  describe "what runs and what a result records" do
    test "a passing and a failing command", %{clone: clone} do
      plan =
        plan(%{
          items: [
            item("p", "true"),
            item("f", "false", %{"verify" => %{"command" => "false", "cwd" => "test"}})
          ]
        })

      outcome = run!(plan, clone, runner(%{"false" => ok(1, "boom")}))

      assert_received {:ran, %{command: "true", cwd: ".", timeout_s: 120, checkout: ^clone}}
      assert_received {:ran, %{command: "false", cwd: "test"}}

      assert %{
               "status" => "pass",
               "kind" => "verify",
               "text" => "text of p",
               "exit_code" => 0,
               "duration_ms" => 10,
               "attempts" => 1,
               "output_excerpt" => "fine"
             } = result(outcome, "p")

      assert %{"status" => "fail", "exit_code" => 1, "command" => "false", "cwd" => "test"} =
               result(outcome, "f")

      assert outcome.head_sha == head(clone)
      assert outcome.merge_base == head(clone)
      assert AcceptanceChecks.verdict(outcome) == :failed
    end

    test "expect.exit and expect.contains", %{clone: clone} do
      verify = fn command, expect ->
        %{"verify" => %{"command" => command, "expect" => expect}}
      end

      plan =
        plan(%{
          items: [
            item("e", "a", verify.("a", %{"exit" => 3})),
            item("c", "b", verify.("b", %{"contains" => "OK"})),
            item("m", "c", verify.("c", %{"contains" => "OK"}))
          ]
        })

      outcome =
        run!(plan, clone, runner(%{"a" => ok(3), "b" => ok(0, "all OK"), "c" => ok(0, "no")}))

      assert Enum.map(outcome.items, & &1["status"]) == ~w(pass pass fail)
    end

    test "the output is redacted and capped at 2 KiB", %{clone: clone} do
      secret = "ghp_" <> String.duplicate("a1B2", 9)
      output = String.duplicate("x", 5_000) <> " " <> secret <> " end"

      outcome = run!(plan(%{items: [item("a", "c")]}), clone, runner(%{"c" => ok(1, output)}))
      excerpt = result(outcome, "a")["output_excerpt"]

      assert byte_size(excerpt) <= 2_048
      assert String.ends_with?(excerpt, " end")
      refute excerpt =~ secret
    end
  end

  describe "timeouts" do
    test "a timed out command is run once more", %{clone: clone} do
      outcome =
        run!(plan(%{items: [item("a", "c")]}), clone, runner(%{"c" => [timed_out(), ok()]}))

      assert %{"status" => "pass", "attempts" => 2} = result(outcome, "a")
    end

    test "a second timeout is a failure", %{clone: clone} do
      outcome = run!(plan(%{items: [item("a", "c")]}), clone, runner(%{"c" => timed_out()}))

      assert %{"status" => "fail", "attempts" => 2, "reason" => reason} = result(outcome, "a")
      assert reason =~ "timed out"
      assert AcceptanceChecks.verdict(outcome) == :failed
    end

    test "an item's timeout_s wins over the default", %{clone: clone} do
      plan =
        plan(%{
          timeout_s: 30,
          items: [
            item("a", "c", %{"verify" => %{"command" => "c", "timeout_s" => 7}}),
            item("b", "d")
          ]
        })

      run!(plan, clone, runner())

      assert_received {:ran, %{command: "c", timeout_s: 7}}
      assert_received {:ran, %{command: "d", timeout_s: 30}}
    end
  end

  describe "unavailable" do
    for {name, answer} <- [
          {"no sandbox", {:unavailable, :no_sandbox}},
          {"test services", {:unavailable, :needs_test_services}},
          {"a missing tool",
           {:ok,
            %{exit_status: 127, output: "sh: mix: not found", duration_ms: 1, timed_out?: false}}},
          {"missing dependencies",
           {:ok,
            %{
              exit_status: 1,
              output: "Unchecked dependencies for environment test",
              duration_ms: 1,
              timed_out?: false
            }}}
        ] do
      test "is what #{name} gives", %{clone: clone} do
        answer = unquote(Macro.escape(answer))
        outcome = run!(plan(%{items: [item("a", "mix test")]}), clone, fn _, _ -> answer end)

        assert %{"status" => "unavailable", "reason" => reason} = result(outcome, "a")
        assert reason != ""
        assert AcceptanceChecks.verdict(outcome) == :unavailable
      end
    end

    test "a script in the checkout that is missing or not executable is a failure",
         %{clone: clone} do
      plan = plan(%{items: [item("m", "./scripts/nope.sh"), item("x", "scripts/check.sh")]})
      outcome = run!(plan, clone, fn _, _ -> ok(126, "Permission denied") end)

      assert Enum.map(outcome.items, & &1["status"]) == ~w(fail fail)
    end

    test "a cwd that is not in the checkout is a failure", %{clone: clone} do
      plan = plan(%{items: [item("a", "c")]})
      outcome = run!(plan, clone, fn _, _ -> {:unavailable, {:bad_cwd, "gone"}} end)

      assert %{"status" => "fail"} = result(outcome, "a")
    end

    test "retry runs only what was unavailable", %{clone: clone} do
      plan = plan(%{items: [item("p", "p"), item("u", "u")]})
      answers = %{"u" => [{:unavailable, :node_lost}, ok()]}
      ctx = ctx(clone, runner(answers))

      assert {:ok, first} = AcceptanceChecks.run(plan, ctx)
      assert AcceptanceChecks.verdict(first) == :unavailable
      assert AcceptanceChecks.retriable?(first)

      assert {:ok, second} = AcceptanceChecks.retry(first, ctx)
      assert AcceptanceChecks.verdict(second) == :clear
      assert %{"status" => "pass", "attempts" => 2} = result(second, "u")

      assert_received {:ran, %{command: "p"}}
      assert_received {:ran, %{command: "u"}}
      assert_received {:ran, %{command: "u"}}
      refute_received {:ran, _}
    end

    test "a failure beside an unavailable item is a failure", %{clone: clone} do
      plan = plan(%{items: [item("f", "f"), item("u", "u")]})

      outcome =
        run!(plan, clone, runner(%{"f" => ok(1), "u" => {:unavailable, :no_sandbox}}))

      assert AcceptanceChecks.verdict(outcome) == :failed
    end

    test "an exhausted budget is not run and not retried", %{clone: clone} do
      plan = plan(%{budget_s: 1, items: [item("a", "a"), item("b", "b")]})

      outcome = run!(plan, clone, runner(%{"a" => ok(0, "", %{duration_ms: 5_000})}))

      assert %{"status" => "unavailable", "reason" => reason} = result(outcome, "b")
      assert reason =~ "budget"
      refute AcceptanceChecks.retriable?(outcome)
      refute_received {:ran, %{command: "b"}}
    end

    test "waiting for a free node holds, it is not unavailable", %{clone: clone} do
      plan = plan(%{items: [item("a", "c")]})

      assert {:hold, info} =
               AcceptanceChecks.run(
                 plan,
                 ctx(clone, fn _, _ -> {:unavailable, :no_node_capacity} end)
               )

      assert info.message =~ "node"
    end
  end

  describe "the checks file" do
    test "is read as committed at the head", %{clone: clone} do
      File.write!(Path.join(clone, "checks.json"), json([item("uncommitted", "x")]))
      outcome = run!(plan(%{path: "checks.json"}), clone, runner())

      assert [%{"id" => "base", "source" => "repo", "status" => "pass"}] = outcome.items
    end

    for {name, content} <- [{"does not parse", "{"}, {"is invalid", ~s|[{"id": "a"}]|}] do
      test "that #{name} is a failure that says so", %{clone: clone} do
        commit!(clone, %{"checks.json" => unquote(content)})
        outcome = run!(plan(%{path: "checks.json"}), clone, runner())

        assert [%{"id" => "checks-file", "status" => "fail", "output_excerpt" => why}] =
                 outcome.items

        assert why =~ "checks.json"
      end
    end

    test "that is missing is a failure that says so", %{clone: clone} do
      outcome = run!(plan(%{path: "nope.json"}), clone, runner())

      assert [%{"status" => "fail", "output_excerpt" => why}] = outcome.items
      assert why =~ "nope.json"
    end

    test "a new or changed command is not run unless the workspace trusts it", %{clone: clone} do
      commit!(clone, %{
        "checks.json" => json([item("base", "changed"), item("new", "added")])
      })

      outcome = run!(plan(%{path: "checks.json"}), clone, runner())

      assert [%{"status" => "not_run"}, %{"status" => "not_run"}] = outcome.items
      refute_received {:ran, _}
      assert AcceptanceChecks.verdict(outcome) == :clear

      trusted = run!(plan(%{path: "checks.json", trust: true}), clone, runner())

      assert Enum.map(trusted.items, & &1["status"]) == ~w(pass pass)
      assert_received {:ran, %{command: "changed", placement: :host}}
    end

    test "an unchanged command runs although its text changed", %{clone: clone} do
      commit!(clone, %{
        "checks.json" =>
          json([item("base", "mix test test/a_test.exs:3", %{"text" => "other words"})])
      })

      outcome = run!(plan(%{path: "checks.json"}), clone, runner())
      assert [%{"status" => "pass"}] = outcome.items
    end

    test "a ticket item runs whatever the branch holds", %{clone: clone} do
      outcome = run!(plan(%{items: [item("t", "anything")]}), clone, runner())
      assert [%{"status" => "pass", "source" => "ticket"}] = outcome.items
    end

    test "a human item in the file is not run", %{clone: clone} do
      commit!(clone, %{
        "checks.json" => json([%{"id" => "h", "text" => "look", "human" => true}])
      })

      outcome = run!(plan(%{path: "checks.json"}), clone, runner())
      assert [%{"id" => "h", "kind" => "human", "status" => "not_run"}] = outcome.items
    end

    test "prose items are no results", %{clone: clone} do
      outcome =
        run!(plan(%{items: [%{"id" => "p", "text" => "prose"}]}), clone, runner())

      assert outcome.items == []
      assert [%{"id" => "p", "source" => "ticket"}] = outcome.prose
      assert AcceptanceChecks.verdict(outcome) == :clear
    end
  end

  describe "append-only, against the merge-base" do
    defp append_only(clone, content, opts \\ []) do
      commit!(clone, %{"checks.json" => content})
      plan = plan(Map.merge(%{path: "checks.json", append_only: true}, Map.new(opts)))
      run!(plan, clone, runner())
    end

    defp violation(outcome), do: Enum.find(outcome.items, &(&1["kind"] == "append_only"))

    test "an item added on the target after the branch was cut is not reported",
         %{clone: clone, origin: origin} do
      GitFixture.commit!(
        origin,
        %{"checks.json" => json([item("base", "mix test test/a_test.exs:3"), item("t", "x")])},
        "another ticket"
      )

      git!(clone, ["fetch", "-q", "origin"])
      commit!(clone, %{"lib/code.ex" => "changed\n"})

      outcome =
        run!(plan(%{path: "checks.json", append_only: true}), clone, runner())

      assert violation(outcome) == nil
      assert AcceptanceChecks.verdict(outcome) == :clear
    end

    test "adding and reordering is fine", %{clone: clone} do
      outcome =
        append_only(
          clone,
          json([item("new", "n"), item("base", "mix test test/a_test.exs:3")])
        )

      assert violation(outcome) == nil
    end

    for {name, items} <- [
          changed: [{"base", "true"}],
          removed: [{"other", "x"}],
          duplicated: [
            {"base", "mix test test/a_test.exs:3"},
            {"base", "mix test test/a_test.exs:3"}
          ]
        ] do
      test "a #{name} item is a failure that names it", %{clone: clone} do
        items = for {id, command} <- unquote(Macro.escape(items)), do: item(id, command)
        outcome = append_only(clone, json(items))

        assert %{"status" => "fail", "output_excerpt" => why} = violation(outcome)
        assert why =~ "base"
        assert why =~ unquote(to_string(name))
        assert AcceptanceChecks.verdict(outcome) == :failed
      end
    end

    test "changed text is a change", %{clone: clone} do
      outcome =
        append_only(
          clone,
          json([item("base", "mix test test/a_test.exs:3", %{"text" => "weaker"})])
        )

      assert %{"status" => "fail"} = violation(outcome)
    end

    test "deleting the file is a failure", %{clone: clone} do
      git!(clone, ["rm", "-q", "checks.json"])
      git!(clone, ["commit", "-q", "-m", "rm"])

      outcome = run!(plan(%{path: "checks.json", append_only: true}), clone, runner())

      assert %{"status" => "fail", "output_excerpt" => why} = violation(outcome)
      assert why =~ "deleted"
    end

    test "with the rule off, changed and removed items are listed and do not block",
         %{clone: clone} do
      commit!(clone, %{"checks.json" => json([item("other", "x")])})
      outcome = run!(plan(%{path: "checks.json"}), clone, runner())

      assert outcome.amended == ["base"]
      assert violation(outcome) == nil
      assert AcceptanceChecks.verdict(outcome) == :clear
    end
  end

  describe "inputs" do
    defp inputs(clone, command) do
      outcome = run!(plan(%{items: [item("a", command)]}), clone, runner())
      r = result(outcome, "a")
      {r["inputs"], r["changed_paths"]}
    end

    test "unchanged, changed and untraceable", %{clone: clone} do
      commit!(clone, %{"test/a_test.exs" => "edited\n"})

      assert inputs(clone, "mix test test/a_test.exs:42") == {"changed", ["test/a_test.exs"]}
      assert inputs(clone, "mix test test/b_test.exs") == {"unchanged", []}
      assert inputs(clone, "make something") == {"untraceable", []}
    end

    test "a new file and a named directory count", %{clone: clone} do
      commit!(clone, %{"test/new_test.exs" => "n\n"})

      assert inputs(clone, "mix test test/new_test.exs") == {"changed", ["test/new_test.exs"]}
      assert inputs(clone, "mix test test") == {"changed", ["test/new_test.exs"]}
      assert inputs(clone, "pytest test/") == {"changed", ["test/new_test.exs"]}
    end

    test "a deleted named file is changed", %{clone: clone} do
      git!(clone, ["rm", "-q", "test/a_test.exs"])
      git!(clone, ["commit", "-q", "-m", "rm"])

      assert inputs(clone, "mix test test/a_test.exs") == {"changed", ["test/a_test.exs"]}
    end

    test "paths are read from the item's cwd, and after a cd", %{clone: clone} do
      commit!(clone, %{"test/a_test.exs" => "edited\n"})

      verify = %{"verify" => %{"command" => "mix test a_test.exs", "cwd" => "test"}}
      outcome = run!(plan(%{items: [item("c", "x", verify)]}), clone, runner())
      assert %{"inputs" => "changed"} = result(outcome, "c")

      assert inputs(clone, "cd test && mix test a_test.exs") ==
               {"changed", ["test/a_test.exs"]}
    end

    test "words that are no path in the tree are passed over", %{clone: clone} do
      commit!(clone, %{"test/a_test.exs" => "edited\n"})

      for command <- [
            "pytest -q test/a_test.exs",
            "mix test --only slow test/a_test.exs",
            "tool --config= test/a_test.exs",
            "tool '' \"\" test/a_test.exs",
            "tool :12 test/a_test.exs",
            "/bin/true test/a_test.exs",
            "cat ../../outside test/a_test.exs",
            "tool --config=/etc/x --out=.. test/a_test.exs",
            "sh -c 'mix test test/a_test.exs'"
          ] do
        assert inputs(clone, command) == {"changed", ["test/a_test.exs"]}, command
      end

      for command <- ["true -q", "/bin/true", "cat ../x", "tool --flag=:3", "cd /tmp && ls -la"] do
        assert inputs(clone, command) == {"untraceable", []}, command
      end
    end

    test "a script and the file a flag names", %{clone: clone} do
      assert inputs(clone, "sh ./scripts/check.sh") == {"unchanged", []}
      assert inputs(clone, "tool --config=Makefile") == {"unchanged", []}
    end
  end
end
