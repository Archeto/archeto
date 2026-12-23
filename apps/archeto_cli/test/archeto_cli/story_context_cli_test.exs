defmodule ArchetoCli.StoryContextCliTest do
  @moduledoc """
  bd-2jtoqw: `--story-context <repo>:<ref>:<path>` on `arb ticket create` /
  `update`, `arb ticket story-updated`, and the story folder on `arb ticket show`.
  """
  use ArchetoCli.CliCase, async: true

  alias ArchetoCli.Cmd.{Create, Issue, Update}
  alias ArchetoCli.Output

  @workspace {{"get", "/api/workspaces"},
              {%{"data" => [%{"id" => "ws-1", "name" => "default", "prefix" => "bd"}]}, 200}}

  @context %{"repo" => "specs", "ref" => "story/auth", "path" => "plans/auth"}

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

  test "create sends the three parts, a path keeping any later colon" do
    stub_routes([
      @workspace,
      recording_route("post", "/api/issues", {%{"id" => "bd-1", "title" => "T"}, 201})
    ])

    {_out, _err, 0} =
      capture(fn ->
        Create.run(["T", "--type", "epic", "--story-context", "specs:story/auth:plans/a:b"])
      end)

    assert_received {:sent, body}
    assert body["story_context"] == %{@context | "path" => "plans/a:b"}
  end

  test "update sends it, and --clear-story-context removes it" do
    stub_routes([
      @workspace,
      recording_route("patch", "/api/issues/bd-1", {%{"id" => "bd-1", "title" => "T"}, 200})
    ])

    {_out, _err, 0} =
      capture(fn ->
        Update.edit_issue(["bd-1", "--story-context", "specs:story/auth:plans/auth"])
      end)

    assert_received {:sent, %{"story_context" => context}}
    assert context == @context

    {_out, _err, 0} = capture(fn -> Update.edit_issue(["bd-1", "--clear-story-context"]) end)
    assert_received {:sent, %{"story_context" => nil}}
  end

  test "a malformed value, or setting and clearing at once, is refused" do
    stub_routes([@workspace])

    for argv <- [
          ["bd-1", "--story-context", "specs:story/auth"],
          ["bd-1", "--story-context", "specs::plans"],
          ["bd-1", "--story-context", "a:b:c", "--clear-story-context"]
        ] do
      {_out, err, code} = capture(fn -> Update.edit_issue(argv) end)
      assert code != 0
      assert err =~ "--story-context"
    end
  end

  @reply %{
    "epic_id" => "bd-9",
    "handled" => [%{"child_id" => "bd-a", "pr_ref" => "#10", "child_title" => "A"}],
    "open" => [%{"child_id" => "bd-b", "pr_ref" => nil, "child_title" => "B"}]
  }

  test "story-updated names children and says what is still open" do
    stub_routes([
      @workspace,
      recording_route("post", "/api/issues/bd-9/story_updated", {@reply, 200})
    ])

    {out, _err, 0} =
      capture(fn ->
        Issue.run(["story-updated", "bd-9", "--child", "bd-a", "--child", "bd-c", "--note", "n"])
      end)

    assert_received {:sent, body}
    assert body == %{"children" => ["bd-a", "bd-c"], "note" => "n"}
    assert out =~ "handled: bd-a (#10)"
    assert out =~ "still open: bd-b"
  end

  test "story-updated --all" do
    reply = %{@reply | "open" => []}

    stub_routes([
      @workspace,
      recording_route("post", "/api/issues/bd-9/story_updated", {reply, 200})
    ])

    {out, _err, 0} = capture(fn -> Issue.run(["story-updated", "bd-9", "--all"]) end)

    assert_received {:sent, %{"all" => true}}
    assert out =~ "still open: none"
  end

  test "story-updated needs an epic and either --child or --all" do
    stub_routes([@workspace])

    for argv <- [["--all"], ["bd-9"], ["bd-9", "--all", "--child", "bd-a"]] do
      {_out, _err, code} = capture(fn -> Issue.run(["story-updated" | argv]) end)
      assert code != 0, inspect(argv)
    end
  end

  test "show prints the folder and the open updates" do
    issue = %{
      "id" => "bd-9",
      "title" => "Epic",
      "effective_story_context" => Map.put(@context, "epic_ids", ["bd-9"]),
      "story_context_due" => "1 child landed since the story folder was last updated: bd-b"
    }

    {out, _err, _} = capture(fn -> Output.emit_issue(issue, :text) end)

    assert out =~ "specs@story/auth:plans/auth"
    assert out =~ "1 child landed"
  end
end
