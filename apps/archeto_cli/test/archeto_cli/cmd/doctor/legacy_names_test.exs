defmodule ArchetoCli.Cmd.Doctor.LegacyNamesTest do
  # Rename bridge (bd-nq9fkd): the check lists names an install still carries from
  # before a rename. It is advice, never a failure.
  use ExUnit.Case, async: true

  alias ArchetoCli.Cmd.Doctor.LegacyNames

  @moduletag :tmp_dir

  # A fake host: an empty home, one project dir, an env map.
  defp opts(%{tmp_dir: tmp}, extra \\ []) do
    home = Path.join(tmp, "home")
    project = Path.join(tmp, "project")
    File.mkdir_p!(home)
    File.mkdir_p!(project)

    Keyword.merge([env: %{}, home: home, project_dirs: [project]], extra)
  end

  defp project(opts), do: hd(opts[:project_dirs])

  test "ok on a clean install", ctx do
    result = LegacyNames.check(opts(ctx))
    assert result.status == :ok
    assert result.detail =~ "no legacy"
  end

  test "the :absent probe is not applicable" do
    assert %{status: :na} = LegacyNames.check(:absent)
  end

  describe "env vars" do
    test "ARBITER_* operator variables are listed, with the name to set instead", ctx do
      o = opts(ctx, env: %{"ARBITER_DATA_HOME" => "/x", "PATH" => "/bin"})
      result = LegacyNames.check(o)

      assert result.status == :warn
      assert result.detail =~ "ARBITER_DATA_HOME"
      refute result.hint =~ "ARCHETO_"
      assert result.hint =~ "WARDMAST_"
      refute result.detail =~ "PATH"
    end

    test "operator ARB_* variables are listed", ctx do
      result = LegacyNames.check(opts(ctx, env: %{"ARB_DATA_HOME" => "/x", "ARB_PORT" => "1"}))

      assert result.status == :warn
      assert result.detail =~ "ARB_DATA_HOME"
      assert result.detail =~ "ARB_PORT"
    end

    test "the frozen worker contract is not a leftover", ctx do
      env = %{
        "ARB_TOKEN" => "t",
        "ARB_HOST" => "h",
        "ARB_WORKSPACE" => "w",
        "ARB_WORKER_BEAD_ID" => "bd-1",
        "ARB_NODE_ID" => "n",
        "ARBITER_MCP_TOKEN" => "t"
      }

      assert LegacyNames.check(opts(ctx, env: env)).status == :ok
    end
  end

  describe "data-home paths" do
    test "a ~/.arbiter directory is listed", ctx do
      o = opts(ctx)
      File.mkdir_p!(Path.join(o[:home], ".arbiter"))

      result = LegacyNames.check(o)
      assert result.status == :warn
      assert result.detail =~ Path.join(o[:home], ".arbiter")
      assert result.hint =~ "migrate-from-arbiter.sh"
      refute result.hint =~ "symlink"
      refute result.hint =~ "MCP"
    end

    test "a ~/.arbiter compat symlink is listed as such", ctx do
      o = opts(ctx)
      File.mkdir_p!(Path.join(o[:home], ".wardmast"))
      File.ln_s!(Path.join(o[:home], ".wardmast"), Path.join(o[:home], ".arbiter"))

      result = LegacyNames.check(o)
      assert result.status == :warn
      assert result.detail =~ "symlink"
      assert result.hint =~ "compat symlink"
      refute result.hint =~ "migrate-from-arbiter.sh"
    end

    test "an env-only finding does not carry data-home or MCP advice", ctx do
      result = LegacyNames.check(opts(ctx, env: %{"ARB_PORT" => "1"}))
      refute result.hint =~ "~/.arbiter"
      refute result.hint =~ "MCP"
    end

    test "ARBITER_TRANSCRIPTS_DIR (set inside workers) is not a leftover", ctx do
      assert LegacyNames.check(opts(ctx, env: %{"ARBITER_TRANSCRIPTS_DIR" => "/t"})).status ==
               :ok
    end

    test "~/.wardmast alone is the current home, not a leftover", ctx do
      o = opts(ctx)
      File.mkdir_p!(Path.join(o[:home], ".wardmast"))
      assert LegacyNames.check(o).status == :ok
    end
  end

  describe "MCP server names" do
    test "an arbiter server in a project .mcp.json is listed", ctx do
      o = opts(ctx)

      File.write!(
        Path.join(project(o), ".mcp.json"),
        Jason.encode!(%{"mcpServers" => %{"arbiter" => %{"url" => "http://x"}}})
      )

      result = LegacyNames.check(o)
      assert result.status == :warn
      assert result.detail =~ ".mcp.json"
      assert result.detail =~ "arbiter"
    end

    test "a wardmast server in .mcp.json is a leftover too, with the command that fixes it",
         ctx do
      o = opts(ctx)

      File.write!(
        Path.join(project(o), ".mcp.json"),
        Jason.encode!(%{"mcpServers" => %{"wardmast" => %{"url" => "http://x"}}})
      )

      result = LegacyNames.check(o)
      assert result.status == :warn
      assert result.detail =~ "MCP server `wardmast`"
      assert result.hint =~ "archeto install mcp --migrate"
      assert result.hint =~ "--from arbiter"
    end

    test "an archeto server in .mcp.json is current, not a leftover", ctx do
      o = opts(ctx)

      File.write!(
        Path.join(project(o), ".mcp.json"),
        Jason.encode!(%{"mcpServers" => %{"archeto" => %{"url" => "http://x"}}})
      )

      assert LegacyNames.check(o).status == :ok
    end

    test "a Codex [mcp_servers.wardmast] table and mcp__wardmast__* allowlist entries are listed",
         ctx do
      o = opts(ctx)
      File.mkdir_p!(Path.join(o[:home], ".codex"))
      File.mkdir_p!(Path.join(o[:home], ".claude"))

      File.write!(
        Path.join(o[:home], ".codex/config.toml"),
        "[mcp_servers.wardmast]\nurl = \"x\"\n"
      )

      File.write!(
        Path.join(o[:home], ".claude/settings.json"),
        Jason.encode!(%{"permissions" => %{"allow" => ["mcp__wardmast__*"]}})
      )

      result = LegacyNames.check(o)
      assert result.status == :warn
      assert result.detail =~ "config.toml"
      assert result.detail =~ "mcp__wardmast__"
      assert result.hint =~ "archeto install mcp --migrate"
    end

    test "a Codex [mcp_servers.arbiter] table is listed", ctx do
      o = opts(ctx)
      File.mkdir_p!(Path.join(o[:home], ".codex"))

      File.write!(Path.join(o[:home], ".codex/config.toml"), """
      model = "x"

      [mcp_servers.arbiter]
      url = "http://127.0.0.1:4848/mcp"

      [mcp_servers.arbiter.env]
      FOO = "bar"
      """)

      result = LegacyNames.check(o)
      assert result.status == :warn
      assert result.detail =~ "config.toml"
    end

    test "mcp__arbiter__* entries in .claude settings allowlists are listed", ctx do
      o = opts(ctx)
      File.mkdir_p!(Path.join(project(o), ".claude"))

      File.write!(
        Path.join(project(o), ".claude/settings.local.json"),
        Jason.encode!(%{
          "permissions" => %{"allow" => ["Bash(git status)", "mcp__arbiter__ticket_show"]}
        })
      )

      File.mkdir_p!(Path.join(o[:home], ".claude"))

      File.write!(
        Path.join(o[:home], ".claude/settings.json"),
        Jason.encode!(%{"permissions" => %{"allow" => ["mcp__arbiter__*"]}})
      )

      result = LegacyNames.check(o)
      assert result.status == :warn
      assert result.detail =~ "settings.local.json"
      assert result.detail =~ "settings.json"
      assert result.detail =~ "mcp__arbiter__"
    end

    test "unreadable or malformed files are skipped, not an error", ctx do
      o = opts(ctx)
      File.write!(Path.join(project(o), ".mcp.json"), "{not json")
      File.mkdir_p!(Path.join(o[:home], ".codex"))
      File.mkdir_p!(Path.join(o[:home], ".codex/config.toml"))

      assert LegacyNames.check(o).status == :ok
    end
  end

  test "several leftovers are all reported in one warning, never a failure", ctx do
    o = opts(ctx, env: %{"ARBITER_PORT" => "1"})
    File.mkdir_p!(Path.join(o[:home], ".arbiter"))

    File.write!(
      Path.join(project(o), ".mcp.json"),
      Jason.encode!(%{"mcpServers" => %{"arbiter" => %{}}})
    )

    result = LegacyNames.check(o)
    assert result.status == :warn
    assert result.detail =~ "ARBITER_PORT"
    assert result.detail =~ ".arbiter"
    assert result.detail =~ ".mcp.json"
  end
end
