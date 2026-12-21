defmodule Archeto.Worker.PushGuardSpawnTest do
  # GH #1448: a fix round's worker runs `git push` itself. The push guard has to
  # be in the spawned agent's own environment.
  # async: false: real worker processes, and the git fixture sets Application env.
  use ExUnit.Case, async: false

  alias Archeto.MCP.Scope
  alias Archeto.Test.GitFixture
  alias Archeto.Worker
  alias Archeto.Worker.ClaudeSession

  import GitFixture, only: [git!: 2]

  @project ~s({"mcpServers":{"project":{"command":"p"}}}\n)

  setup do
    ctx = GitFixture.forge_and_checkout(%{"README.md" => "readme\n", ".mcp.json" => @project})
    repo = ctx.checkout
    git!(repo, ["checkout", "-q", "-b", "feat"])
    git!(repo, ["push", "-q", "origin", "feat"])
    Map.put(ctx, :repo, repo)
  end

  defp run(repo, script, opts) do
    task_id = "push-guard-#{System.unique_integer([:positive])}"
    {:ok, pid} = Worker.start(task_id: task_id, repo: "arbiter")
    on_exit(fn -> Archeto.Test.ProcessCleanup.stop(pid, :normal) end)

    {:ok, _port} =
      ClaudeSession.start(
        [
          owner: pid,
          worktree_path: repo,
          command: ["sh", "-c", script <> "\necho finished"],
          topic: "worker:" <> task_id
        ] ++ opts
      )

    wait_for_exit(pid, System.monotonic_time(:millisecond) + 30_000)
  end

  defp wait_for_exit(pid, deadline) do
    meta = Worker.state(pid).meta

    cond do
      meta[:exit_status] != nil ->
        Enum.join(meta.output_lines, "\n")

      System.monotonic_time(:millisecond) > deadline ->
        flunk("the session did not exit")

      true ->
        Process.sleep(50)
        wait_for_exit(pid, deadline)
    end
  end

  test "a fix round's own push of a token-bearing .mcp.json is refused", ctx do
    token = Scope.mint_worker(%{id: "bd-fix", workspace_id: "ws-fix"}, "widget")
    before = git!(ctx.forge, ["rev-parse", "refs/heads/feat"])

    script = """
    printf '{"mcpServers":{"a":{"headers":{"Authorization":"Bearer %s"}}}}' "$ARB_TOKEN" > .mcp.json
    echo code > code.txt
    git add -A
    git commit -q -m fix
    git push origin HEAD:refs/heads/feat
    echo "push status $?"
    """

    out = run(ctx.repo, script, arb_token: token)

    assert out =~ "arbiter: push refused"
    refute out =~ "push status 0"
    refute out =~ token
    assert git!(ctx.forge, ["rev-parse", "refs/heads/feat"]) == before
  end

  test "an ordinary push from the spawn goes through", ctx do
    script = """
    echo code > code.txt
    git add -A
    git commit -q -m work
    git push origin HEAD:refs/heads/feat
    echo "push status $?"
    """

    out = run(ctx.repo, script, arb_token: "tok-ordinary")

    assert out =~ "push status 0"

    assert git!(ctx.forge, ["rev-parse", "refs/heads/feat"]) ==
             git!(ctx.repo, ["rev-parse", "HEAD"])
  end

  test "the hooks live outside the checkout and leave it clean", ctx do
    out = run(ctx.repo, ~s(git config --get core.hooksPath; git status --porcelain), [])

    assert out =~ ".arb-git-hooks"
    assert git!(ctx.repo, ["status", "--porcelain"]) == ""
    refute File.exists?(Path.join(ctx.repo, ".arbiter"))
  end
end
