defmodule ArchetoCli.AcceptanceChecksFlagsTest do
  @moduledoc """
  bd-mag0uy: `--acceptance-checks <path>` and `--[no-]acceptance-append-only` on
  `arb ticket create` / `update`, the checks on `arb ticket show`, and their
  results on `arb review rounds`.
  """
  use ArchetoCli.CliCase, async: true

  alias ArchetoCli.Cmd.{Create, Review, Update}
  alias ArchetoCli.Output

  @workspace {{"get", "/api/workspaces"},
              {%{"data" => [%{"id" => "ws-1", "name" => "default", "prefix" => "bd"}]}, 200}}

  defp recording_route(verb, path, reply) do
    test = self()

    {{verb, path},
     fn conn ->
       {:ok, body, conn} = Plug.Conn.read_body(conn)
       send(test, {:sent, Jason.decode!(body)})

       conn
       |> Plug.Conn.put_status(elem(reply, 1))
       |> Req.Test.json(elem(reply, 0))
     end}
  end

  defp create_route,
    do: recording_route("post", "/api/issues", {%{"id" => "bd-1", "title" => "T"}, 201})

  defp update_route,
    do: recording_route("patch", "/api/issues/bd-1", {%{"id" => "bd-1", "title" => "T"}, 200})

  test "create sends the checks file path and the append-only rule" do
    stub_routes([@workspace, create_route()])

    {_out, _err, 0} =
      capture(fn ->
        Create.run(["T", "--acceptance-checks", "checks/t.json", "--acceptance-append-only"])
      end)

    assert_receive {:sent, body}
    assert body["acceptance_checks_path"] == "checks/t.json"
    assert body["acceptance_append_only"] == true
    refute Map.has_key?(body, "acceptance")
  end

  test "create without the flags sends nothing" do
    stub_routes([@workspace, create_route()])

    {_out, _err, 0} = capture(fn -> Create.run(["T"]) end)

    assert_receive {:sent, body}
    refute Map.has_key?(body, "acceptance_checks_path")
    refute Map.has_key?(body, "acceptance_append_only")
  end

  test "update sets them, turns the rule off, and --clear-acceptance-checks empties them" do
    stub_routes([update_route()])

    {_out, _err, 0} =
      capture(fn ->
        Update.run(["bd-1", "--acceptance-checks", "c.json", "--no-acceptance-append-only"])
      end)

    assert_receive {:sent, body}
    assert body == %{"acceptance_checks_path" => "c.json", "acceptance_append_only" => false}

    {_out, _err, 0} = capture(fn -> Update.run(["bd-1", "--clear-acceptance-checks"]) end)
    assert_receive {:sent, body}
    assert body == %{"acceptance_checks" => [], "acceptance_checks_path" => ""}
  end

  test "setting and clearing together is refused" do
    {_out, err, exit_code} =
      capture(fn ->
        Update.run(["bd-1", "--acceptance-checks", "c.json", "--clear-acceptance-checks"])
      end)

    assert exit_code == 1
    assert err =~ "cannot be combined"
  end

  test "ticket show prints the checks" do
    text =
      Output.format_issue_detail(%{
        "id" => "bd-1",
        "title" => "T",
        "acceptance_checks" => [
          %{"id" => "c1", "text" => "tests pass", "verify" => %{"command" => "mix test"}},
          %{"id" => "c2", "text" => "reads well", "verify" => nil}
        ],
        "acceptance_checks_path" => "checks.json",
        "acceptance_append_only" => true
      })

    assert text =~ "Acceptance checks:"
    assert text =~ "c1: tests pass — `mix test`"
    assert text =~ "c2: reads well"
    assert text =~ "checks.json (append-only)"

    refute Output.format_issue_detail(%{
             "id" => "bd-1",
             "title" => "T",
             "acceptance_checks" => [],
             "acceptance_checks_path" => nil
           }) =~ "Acceptance checks"
  end

  test "review rounds says what the checks did in each round" do
    stub_routes([
      {{"get", "/api/review_gate_rounds"},
       {%{
          "data" => [
            %{
              "round" => 1,
              "role" => "review",
              "verdict" => "request_changes",
              "check_results" => %{
                "items" => [
                  %{"id" => "c1", "status" => "fail"},
                  %{"id" => "c2", "status" => "pass"}
                ]
              }
            },
            %{"round" => 2, "role" => "impl", "check_results" => nil}
          ]
        }, 200}}
    ])

    {out, _err, 0} = capture(fn -> Review.run(["rounds", "bd-1"]) end)

    assert out =~ "checks: c1 fail, c2 pass"
    assert out |> String.split("\n") |> Enum.count(&(&1 =~ "checks:")) == 1
  end
end
