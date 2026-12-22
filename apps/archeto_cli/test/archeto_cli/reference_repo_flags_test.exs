defmodule ArchetoCli.ReferenceRepoFlagsTest do
  @moduledoc """
  bd-6hu632: `--ref-repo <repo>@<ref>` on `arb ticket create` / `arb ticket
  update`, and the references on `arb ticket show`.
  """
  use ArchetoCli.CliCase, async: true

  alias ArchetoCli.Cmd.{Create, Update}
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

  defp update_route,
    do: recording_route("patch", "/api/issues/bd-1", {%{"id" => "bd-1", "title" => "T"}, 200})

  test "create sends one entry per flag" do
    stub_routes([
      @workspace,
      recording_route("post", "/api/issues", {%{"id" => "bd-1", "title" => "T"}, 201})
    ])

    {_out, _err, 0} =
      capture(fn ->
        Create.run(["T", "--ref-repo", "specs@main", "--ref-repo", "acme/docs@refs/tags/v1"])
      end)

    assert_receive {:sent, body}

    assert body["reference_repos"] == [
             %{"repo" => "specs", "ref" => "main"},
             %{"repo" => "acme/docs", "ref" => "refs/tags/v1"}
           ]
  end

  test "create without the flag sends nothing" do
    stub_routes([
      @workspace,
      recording_route("post", "/api/issues", {%{"id" => "bd-1", "title" => "T"}, 201})
    ])

    {_out, _err, 0} = capture(fn -> Create.run(["T"]) end)

    assert_receive {:sent, body}
    refute Map.has_key?(body, "reference_repos")
  end

  test "update replaces the list, and --clear-ref-repos empties it" do
    stub_routes([update_route()])

    {_out, _err, 0} = capture(fn -> Update.run(["bd-1", "--ref-repo", "specs@v2"]) end)
    assert_receive {:sent, %{"reference_repos" => [%{"repo" => "specs", "ref" => "v2"}]}}

    {_out, _err, 0} = capture(fn -> Update.run(["bd-1", "--clear-ref-repos"]) end)
    assert_receive {:sent, %{"reference_repos" => []}}
  end

  test "a flag without both halves is refused before any request" do
    for bad <- ["specs", "@main", "specs@"] do
      {_out, err, exit_code} = capture(fn -> Update.run(["bd-1", "--ref-repo", bad]) end)

      assert exit_code == 1
      assert err =~ "<repo>@<ref>"
    end
  end

  test "setting and clearing together is refused" do
    {_out, err, exit_code} =
      capture(fn -> Update.run(["bd-1", "--ref-repo", "specs@v2", "--clear-ref-repos"]) end)

    assert exit_code == 1
    assert err =~ "cannot be combined"
  end

  test "ticket show prints the effective references and where they come from" do
    text =
      Output.format_issue_detail(%{
        "id" => "bd-1",
        "title" => "T",
        "effective_reference_repos" => [
          %{"repo" => "specs", "ref" => "main", "source" => "ticket"},
          %{"repo" => "docs", "ref" => "v1", "source" => "epic", "epic_id" => "bd-9"}
        ]
      })

    assert text =~ "References:"
    assert text =~ "specs@main"
    assert text =~ "docs@v1 (from bd-9)"

    assert Output.format_issue_detail(%{
             "id" => "bd-1",
             "title" => "T",
             "effective_reference_repos" => [],
             "reference_repos_error" => "the reference is ambiguous"
           }) =~ "the reference is ambiguous"

    refute Output.format_issue_detail(%{"id" => "bd-1", "title" => "T"}) =~ "References:"
  end
end
