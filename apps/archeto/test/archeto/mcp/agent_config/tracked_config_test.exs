defmodule Archeto.MCP.AgentConfig.TrackedConfigTest do
  # GH #1448: a repo that TRACKS its own agent config must never have it
  # overwritten by the token-bearing per-spawn config (`info/exclude` does not
  # protect a tracked path).
  use ExUnit.Case, async: true

  alias Archeto.MCP.AgentConfig
  alias Archeto.MCP.AgentConfig.Claude

  @project_config ~s({"mcpServers":{"project":{"type":"stdio","command":"project-mcp"}}}\n)
  @opts [mcp_url: "http://127.0.0.1:4848/mcp", scope_token: "tok-tracked"]

  setup do
    dir = Path.join(System.tmp_dir!(), "mcp-tracked-#{System.unique_integer([:positive])}")
    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    git!(repo, ["init", "-q", "-b", "main"])
    git!(repo, ["config", "user.email", "t@example.com"])
    git!(repo, ["config", "user.name", "T"])
    git!(repo, ["config", "commit.gpgsign", "false"])
    File.write!(Path.join(repo, "README.md"), "hello\n")
    git!(repo, ["add", "README.md"])
    git!(repo, ["commit", "-q", "-m", "initial"])
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, repo: repo, dir: dir}
  end

  defp git!(cwd, args) do
    {out, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)
    out
  end

  defp track!(repo, rel, content) do
    path = Path.join(repo, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    git!(repo, ["add", "-f", rel])
    git!(repo, ["commit", "-q", "-m", "track #{rel}"])
    path
  end

  defp status(repo), do: git!(repo, ["status", "--porcelain", "--untracked-files=all"])

  describe "Claude: tracked .mcp.json" do
    test "is left untouched and the config goes to an ignored path", %{repo: repo} do
      tracked = track!(repo, ".mcp.json", @project_config)

      assert :ok = AgentConfig.write(:claude, repo, @opts)

      assert File.read!(tracked) == @project_config
      assert status(repo) == ""

      path = Claude.config_path(repo)
      assert path == Path.join(repo, ".arbiter/mcp.json")

      assert %{"mcpServers" => %{"archeto" => %{"headers" => %{"Authorization" => auth}}}} =
               path |> File.read!() |> Jason.decode!()

      assert auth == "Bearer tok-tracked"
      assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600

      git!(repo, ["add", "-A"])
      assert status(repo) == ""
    end

    test "holds in a linked worktree, and a re-injection is idempotent", %{repo: repo, dir: dir} do
      track!(repo, ".mcp.json", @project_config)
      wt = Path.join(dir, "wt")
      git!(repo, ["worktree", "add", "-q", wt, "-b", "feat"])

      assert :ok = AgentConfig.write(:claude, wt, @opts)
      assert :ok = AgentConfig.write(:claude, wt, Keyword.put(@opts, :scope_token, "tok-two"))

      assert File.read!(Path.join(wt, ".mcp.json")) == @project_config
      assert File.read!(Claude.config_path(wt)) =~ "tok-two"
      git!(wt, ["add", "-A"])
      assert status(wt) == ""
    end

    test "a copy an older version overwrote is restored", %{repo: repo} do
      tracked = track!(repo, ".mcp.json", @project_config)
      File.write!(tracked, Jason.encode!(Claude.config_map(@opts), pretty: true))

      assert :ok = AgentConfig.write(:claude, repo, @opts)

      assert File.read!(tracked) == @project_config
      assert status(repo) == ""
    end

    test "the project's own uncommitted edit is not reverted", %{repo: repo} do
      tracked = track!(repo, ".mcp.json", @project_config)
      edited = ~s({"mcpServers":{"other":{"type":"stdio","command":"x"}}}\n)
      File.write!(tracked, edited)

      assert :ok = AgentConfig.write(:claude, repo, @opts)

      assert File.read!(tracked) == edited
    end

    test "a symlinked .mcp.json is never written through", %{repo: repo} do
      real = track!(repo, "config/mcp.json", @project_config)
      File.ln_s!("config/mcp.json", Path.join(repo, ".mcp.json"))

      assert :ok = AgentConfig.write(:claude, repo, @opts)

      assert File.read!(real) == @project_config
      assert Claude.config_path(repo) == Path.join(repo, ".arbiter/mcp.json")
    end

    test "a tracked fallback path is refused rather than overwritten", %{repo: repo} do
      track!(repo, ".mcp.json", @project_config)
      fallback = track!(repo, ".arbiter/mcp.json", "{}\n")

      assert {:error, :tracked_config} = AgentConfig.write(:claude, repo, @opts)
      assert File.read!(fallback) == "{}\n"
      assert status(repo) == ""
    end
  end

  describe "Claude: untracked .mcp.json (unchanged)" do
    test "still writes .mcp.json at the worktree root", %{repo: repo} do
      assert :ok = AgentConfig.write(:claude, repo, @opts)

      assert Claude.config_path(repo) == Path.join(repo, ".mcp.json")
      assert File.read!(Path.join(repo, ".mcp.json")) =~ "Bearer tok-tracked"
      refute File.exists?(Path.join(repo, ".arbiter/mcp.json"))
      assert status(repo) == ""
    end

    test "a non-git directory is written as before", %{dir: dir} do
      plain = Path.join(dir, "plain")
      File.mkdir_p!(plain)

      assert :ok = AgentConfig.write(:claude, plain, @opts)
      assert :ok = AgentConfig.write(:claude, plain, @opts)
      assert Claude.config_path(plain) == Path.join(plain, ".mcp.json")
    end
  end

  describe "Codex: tracked .codex/config.toml" do
    test "is left untouched (the spawn carries the server in -c overrides)", %{repo: repo} do
      tracked = track!(repo, ".codex/config.toml", "model = \"x\"\n")

      assert :ok = AgentConfig.write(:codex, repo, @opts)

      assert File.read!(tracked) == "model = \"x\"\n"
      assert status(repo) == ""
    end

    test "other tracked .codex files do not stop the untracked config", %{repo: repo} do
      track!(repo, ".codex/instructions.md", "hi\n")

      assert :ok = AgentConfig.write(:codex, repo, @opts)

      assert File.read!(Path.join(repo, ".codex/config.toml")) =~ "[mcp_servers.archeto]"
    end
  end

  describe "Gemini: tracked .gemini/settings.json" do
    test "is left untouched and the write is refused", %{repo: repo} do
      tracked = track!(repo, ".gemini/settings.json", "{\"theme\":\"x\"}\n")

      assert {:error, :unsupported} =
               AgentConfig.write(:gemini, repo, Keyword.put(@opts, :cli, :gemini))

      assert File.read!(tracked) == "{\"theme\":\"x\"}\n"
      assert status(repo) == ""
    end
  end
end
