defmodule Archeto.Worker.PushGuardTest do
  # GH #1448: a commit carrying a worker's bearer token (or a refused agent
  # config path) must not reach the remote, whoever runs the push.
  # async: false: the git fixture points the worktree root (Application env) elsewhere.
  use ExUnit.Case, async: false

  alias Archeto.MCP.Scope
  alias Archeto.Test.GitFixture
  alias Archeto.Worker.PushGuard
  alias Archeto.Worker.Worktree

  import GitFixture, only: [git!: 2, commit!: 3]

  @project ~s({"mcpServers":{"project":{"command":"p"}}}\n)

  setup do
    ctx = GitFixture.forge_and_checkout(%{"README.md" => "readme\n", ".mcp.json" => @project})
    repo = ctx.checkout
    git!(repo, ["checkout", "-q", "-b", "feat"])
    git!(repo, ["push", "-q", "origin", "feat"])

    hooks = Path.join(Path.dirname(repo), "guard-hooks")
    :ok = PushGuard.install(hooks, repo)

    token = Scope.mint_worker(%{id: "bd-push", workspace_id: "ws-push"}, "widget")

    Map.merge(ctx, %{repo: repo, hooks: hooks, token: token})
  end

  defp token_config(token) do
    Jason.encode!(
      %{
        "mcpServers" => %{
          "archeto" => %{"headers" => %{"Authorization" => "Bearer " <> token}}
        }
      },
      pretty: true
    )
  end

  # `git push` as the worker's shell would run it: under the spawn's env.
  defp push(cwd, ctx, refspec \\ "HEAD:refs/heads/feat", extra_env \\ []) do
    env = PushGuard.env(ctx.hooks, extra_env) |> Enum.filter(&is_binary(elem(&1, 1)))
    System.cmd("git", ["push", "origin", refspec], cd: cwd, env: env, stderr_to_stdout: true)
  end

  defp remote_head(ctx), do: git!(ctx.forge, ["rev-parse", "refs/heads/feat"])

  defp assert_refused(ctx, cwd \\ nil, extra_env \\ []) do
    before = remote_head(ctx)
    {out, status} = push(cwd || ctx.repo, ctx, "HEAD:refs/heads/feat", extra_env)
    assert status != 0, "expected the push to be refused, got:\n#{out}"
    assert out =~ "arbiter: push refused"
    assert remote_head(ctx) == before
    out
  end

  describe "the pre-push hook" do
    test "a fix-round push of a tracked .mcp.json carrying a token is refused", ctx do
      commit!(ctx.repo, %{".mcp.json" => token_config(ctx.token)}, "fix: and the config")

      assert assert_refused(ctx) =~ ".mcp.json"
    end

    test "a push that adds .mcp.json is refused", ctx do
      git!(ctx.repo, ["rm", "-q", ".mcp.json"])
      git!(ctx.repo, ["commit", "-q", "-m", "drop"])
      {_, 0} = push(ctx.repo, ctx)
      commit!(ctx.repo, %{".mcp.json" => "{}\n"}, "add it back")

      assert assert_refused(ctx) =~ ".mcp.json"
    end

    test "the spawn's own token is refused in any file", ctx do
      commit!(ctx.repo, %{"notes.txt" => "TOKEN=#{ctx.token}\n"}, "notes")

      out = assert_refused(ctx, nil, [{"ARB_TOKEN", ctx.token}])
      refute out =~ ctx.token
    end

    test "a token removed by a later commit is still in the history pushed", ctx do
      commit!(ctx.repo, %{".mcp.json" => token_config(ctx.token)}, "leak")
      commit!(ctx.repo, %{".mcp.json" => @project}, "restore")

      assert_refused(ctx)
    end

    test "a token introduced by a merge resolution is refused", ctx do
      git!(ctx.repo, ["checkout", "-q", "main"])
      commit!(ctx.repo, %{".mcp.json" => "{\"a\":1}\n"}, "main side")
      git!(ctx.repo, ["push", "-q", "origin", "main"])
      git!(ctx.repo, ["checkout", "-q", "feat"])
      commit!(ctx.repo, %{".mcp.json" => "{\"b\":2}\n"}, "feat side")
      {_, 0} = push(ctx.repo, ctx)

      {_, _} = System.cmd("git", ["merge", "main"], cd: ctx.repo, stderr_to_stdout: true)
      File.write!(Path.join(ctx.repo, ".mcp.json"), token_config(ctx.token))
      git!(ctx.repo, ["commit", "-q", "-am", "merge main"])

      assert_refused(ctx)
    end

    test "a linked worktree of the guarded repo is guarded too", ctx do
      wt = Path.join(Path.dirname(ctx.repo), "other-wt")
      git!(ctx.repo, ["worktree", "add", "-q", "--detach", wt, "feat"])
      commit!(wt, %{".mcp.json" => token_config(ctx.token)}, "leak elsewhere")

      assert_refused(ctx, wt)
    end

    test "the project's own config edits and ordinary commits still push", ctx do
      edited = ~s({"mcpServers":{"project":{"headers":{"Authorization":"Bearer ${KEY}"}}}}\n)
      commit!(ctx.repo, %{".mcp.json" => edited, "lib/a.ex" => "a\n"}, "real work")

      assert {_, 0} = push(ctx.repo, ctx, "HEAD:refs/heads/feat", [{"ARB_TOKEN", ctx.token}])
    end

    test "the repo's own pre-push hook still runs, and can still refuse", ctx do
      marker = Path.join(Path.dirname(ctx.repo), "own-hook-ran")
      hook = Path.join(ctx.repo, ".git/hooks/pre-push")
      File.write!(hook, "#!/bin/sh\ncat > #{marker}\nexit 1\n")
      File.chmod!(hook, 0o755)
      commit!(ctx.repo, %{"lib/a.ex" => "a\n"}, "work")

      assert {_, status} = push(ctx.repo, ctx)
      assert status != 0
      assert File.read!(marker) =~ "refs/heads/feat"
    end

    test "an unrelated repo keeps its own hooks and is not held to the path rules", ctx do
      other =
        GitFixture.forge_and_checkout(%{"README.md" => "x\n"})

      marker = Path.join(Path.dirname(other.checkout), "other-hook-ran")
      hook = Path.join(other.checkout, ".git/hooks/pre-commit")
      File.write!(hook, "#!/bin/sh\ntouch #{marker}\n")
      File.chmod!(hook, 0o755)
      File.write!(Path.join(other.checkout, ".mcp.json"), "{}\n")

      env = PushGuard.env(ctx.hooks, [])
      opts = [cd: other.checkout, env: env, stderr_to_stdout: true]
      {_, 0} = System.cmd("git", ["add", "-A"], opts)
      {_, 0} = System.cmd("git", ["commit", "-q", "-m", "fixture"], opts)

      assert File.exists?(marker)
      assert {_, 0} = System.cmd("git", ["push", "-q", "origin", "HEAD"], opts)
    end
  end

  describe "env/2" do
    test "appends to config the spawn already carries rather than replacing it", ctx do
      pairs = [
        {"GIT_CONFIG_COUNT", "1"},
        {"GIT_CONFIG_KEY_0", "user.name"},
        {"GIT_CONFIG_VALUE_0", "x"}
      ]

      env = Map.new(PushGuard.env(ctx.hooks, pairs))

      assert env["GIT_CONFIG_COUNT"] == "2"
      assert env["GIT_CONFIG_KEY_0"] == "user.name"
      assert env["GIT_CONFIG_KEY_1"] == "core.hooksPath"
      assert env["GIT_CONFIG_VALUE_1"] == ctx.hooks
    end

    test "an unset GIT_CONFIG_COUNT counts as none", ctx do
      env = Map.new(PushGuard.env(ctx.hooks, [{"GIT_CONFIG_COUNT", nil}]))

      assert env["GIT_CONFIG_COUNT"] == "1"
      assert env["GIT_CONFIG_KEY_0"] == "core.hooksPath"
    end
  end

  describe "host-side pushes and the commit gate" do
    test "Worktree.push/2 refuses a tracked .mcp.json that carries a token", ctx do
      commit!(ctx.repo, %{".mcp.json" => token_config(ctx.token)}, "fix round")
      before = remote_head(ctx)

      assert {:error, {:refused_paths, [".mcp.json"]}} = Worktree.push(ctx.repo, branch: "feat")
      assert remote_head(ctx) == before
    end

    test "Worktree.push/2 refuses an added .mcp.json", ctx do
      commit!(ctx.repo, %{".gemini/settings.json" => "{}\n"}, "add gemini")

      assert {:error, {:refused_paths, [".gemini/settings.json"]}} =
               Worktree.push(ctx.repo, branch: "feat")
    end

    test "Worktree.push/2 pushes ordinary work and the project's own config edits", ctx do
      commit!(ctx.repo, %{".mcp.json" => "{}\n", "lib/a.ex" => "a\n"}, "work")

      assert {:ok, _} = Worktree.push(ctx.repo, branch: "feat")
    end

    test "the commit gate sees a token in a modified tracked file", ctx do
      commit!(ctx.repo, %{".mcp.json" => token_config(ctx.token)}, "leak")

      assert {:ok, [".mcp.json"]} = Worktree.injected_config_paths_in_commits(ctx.repo, "main")
    end

    test "the commit gate sees an expired token, but not a lookalike", ctx do
      expired = Archeto.MCP.mint(%{tier: :worker}, max_age: -1)

      commit!(ctx.repo, %{"a.txt" => "SFMyNTY.bm90LW91cnM.bm90LWEtc2lnbmF0dXJl\n"}, "fixture")
      assert {:ok, []} = Worktree.injected_config_paths_in_commits(ctx.repo, "main")

      commit!(ctx.repo, %{"b.txt" => "#{expired}\n"}, "old token")
      assert {:ok, ["b.txt"]} = Worktree.injected_config_paths_in_commits(ctx.repo, "main")
    end

    test "the commit gate allows the project's own config edit", ctx do
      commit!(ctx.repo, %{".mcp.json" => "{}\n"}, "project edit")

      assert {:ok, false} = Worktree.has_injected_config_in_commits?(ctx.repo, "main")
    end
  end
end
