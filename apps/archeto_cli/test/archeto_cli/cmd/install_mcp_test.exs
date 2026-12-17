defmodule ArchetoCli.Cmd.InstallMcpTest do
  # `archeto install mcp --migrate` (R3, docs/rename/archeto.md): the MCP server name is a
  # key in the operator's own client config, which the server cannot shim, so the CLI
  # rewrites it: `.mcp.json`, Codex `config.toml` and `.claude` settings allowlists.
  use ArchetoCli.CliCase, async: true

  alias ArchetoCli.Cmd.InstallMcp

  @moduletag :tmp_dir

  defp host(%{tmp_dir: tmp}) do
    home = Path.join(tmp, "home")
    project = Path.join(tmp, "project")
    File.mkdir_p!(Path.join(home, ".codex"))
    File.mkdir_p!(Path.join(home, ".claude"))
    File.mkdir_p!(Path.join(project, ".claude"))
    [home: home, project_dirs: [project]]
  end

  defp write_json!(path, map), do: File.write!(path, Jason.encode!(map, pretty: true) <> "\n")
  defp read_json!(path), do: path |> File.read!() |> Jason.decode!()

  # The fixture: what an operator's wardmast-era machine looks like.
  defp seed!(o) do
    [project] = o[:project_dirs]

    write_json!(Path.join(project, ".mcp.json"), %{
      "mcpServers" => %{
        "wardmast" => %{"type" => "http", "url" => "http://127.0.0.1:4848/mcp"},
        "other" => %{"url" => "http://other/mcp"}
      }
    })

    File.write!(Path.join(o[:home], ".codex/config.toml"), """
    model = "gpt"

    [mcp_servers.wardmast]
    url = "http://127.0.0.1:4848/mcp"
    bearer_token_env_var = "ARBITER_MCP_TOKEN"

    [mcp_servers.wardmast.http_headers]
    X-Foo = "wardmast stays in values"

    [mcp_servers.personal]
    url = "http://p/mcp"
    """)

    write_json!(Path.join(o[:home], ".claude/settings.json"), %{
      "permissions" => %{
        "allow" => ["Bash(git status)", "mcp__wardmast__*", "mcp__wardmast__ticket_show"],
        "deny" => ["mcp__wardmast__worker_stop"]
      },
      "enabledMcpjsonServers" => ["wardmast", "other"]
    })

    write_json!(Path.join(project, ".claude/settings.local.json"), %{
      "permissions" => %{"allow" => ["mcp__wardmast__quota_get", "mcp__other__x"]},
      "disabledMcpjsonServers" => ["wardmast"]
    })

    o
  end

  describe "migrate/1" do
    test "rewrites .mcp.json, Codex config.toml and .claude allowlists from wardmast to archeto",
         ctx do
      o = seed!(host(ctx))
      [project] = o[:project_dirs]

      assert {:ok, report} = InstallMcp.migrate(o)
      assert report.from == "wardmast"
      assert report.to == "archeto"
      assert length(report.changes) == 4

      mcp = read_json!(Path.join(project, ".mcp.json"))
      assert Map.keys(mcp["mcpServers"]) |> Enum.sort() == ["archeto", "other"]
      assert mcp["mcpServers"]["archeto"]["url"] == "http://127.0.0.1:4848/mcp"

      toml = File.read!(Path.join(o[:home], ".codex/config.toml"))
      assert toml =~ "[mcp_servers.archeto]"
      assert toml =~ "[mcp_servers.archeto.http_headers]"
      refute toml =~ "[mcp_servers.wardmast"
      # Only the table names move; a value that mentions the old name is the operator's.
      assert toml =~ ~s(X-Foo = "wardmast stays in values")
      assert toml =~ "[mcp_servers.personal]"
      assert toml =~ ~s(bearer_token_env_var = "ARBITER_MCP_TOKEN")

      user = read_json!(Path.join(o[:home], ".claude/settings.json"))

      assert user["permissions"]["allow"] ==
               ["Bash(git status)", "mcp__archeto__*", "mcp__archeto__ticket_show"]

      assert user["permissions"]["deny"] == ["mcp__archeto__worker_stop"]
      assert user["enabledMcpjsonServers"] == ["archeto", "other"]

      local = read_json!(Path.join(project, ".claude/settings.local.json"))
      assert local["permissions"]["allow"] == ["mcp__archeto__quota_get", "mcp__other__x"]
      assert local["disabledMcpjsonServers"] == ["archeto"]
    end

    test "is idempotent: a second run changes nothing", ctx do
      o = seed!(host(ctx))
      assert {:ok, %{changes: [_ | _]}} = InstallMcp.migrate(o)

      snapshot = snapshot(o)
      assert {:ok, %{changes: []}} = InstallMcp.migrate(o)
      assert snapshot(o) == snapshot
    end

    test "--from/--to roll it back: archeto -> wardmast", ctx do
      o = seed!(host(ctx))
      before = snapshot(o)
      assert {:ok, _} = InstallMcp.migrate(o)
      refute snapshot(o) == before

      assert {:ok, %{from: "archeto", to: "wardmast", changes: [_ | _]}} =
               InstallMcp.migrate(Keyword.merge(o, from: "archeto", to: "wardmast"))

      # Same content as the fixture (JSON files are re-encoded, so compare decoded).
      assert normalise(snapshot(o)) == normalise(before)
    end

    test "--from arbiter migrates the older name", ctx do
      o = host(ctx)
      [project] = o[:project_dirs]

      write_json!(Path.join(project, ".mcp.json"), %{"mcpServers" => %{"arbiter" => %{}}})

      write_json!(Path.join(project, ".claude/settings.json"), %{
        "permissions" => %{"allow" => ["mcp__arbiter__*"]}
      })

      assert {:ok, %{changes: [_, _]}} = InstallMcp.migrate(Keyword.put(o, :from, "arbiter"))

      assert read_json!(Path.join(project, ".mcp.json"))["mcpServers"] |> Map.keys() == [
               "archeto"
             ]
    end

    test "dry run reports the changes and writes nothing", ctx do
      o = seed!(host(ctx))
      before = snapshot(o)

      assert {:ok, %{changes: changes, dry_run: true}} =
               InstallMcp.migrate(Keyword.put(o, :dry_run, true))

      assert length(changes) == 4
      assert snapshot(o) == before
    end

    test "a project that has both servers keeps the new one and drops the old", ctx do
      o = host(ctx)
      [project] = o[:project_dirs]

      write_json!(Path.join(project, ".mcp.json"), %{
        "mcpServers" => %{"wardmast" => %{"url" => "old"}, "archeto" => %{"url" => "new"}}
      })

      assert {:ok, %{changes: [_]}} = InstallMcp.migrate(o)

      assert read_json!(Path.join(project, ".mcp.json"))["mcpServers"] ==
               %{"archeto" => %{"url" => "new"}}
    end

    test "a Codex config that already has both tables is left alone and reported", ctx do
      o = host(ctx)

      File.write!(Path.join(o[:home], ".codex/config.toml"), """
      [mcp_servers.wardmast]
      url = "old"

      [mcp_servers.archeto]
      url = "new"
      """)

      before = snapshot(o)
      assert {:ok, %{changes: [], conflicts: [conflict]}} = InstallMcp.migrate(o)
      assert conflict =~ "config.toml"
      assert snapshot(o) == before
    end

    test "missing and malformed files are skipped", ctx do
      o = host(ctx)
      [project] = o[:project_dirs]
      File.write!(Path.join(project, ".mcp.json"), "{not json")
      File.mkdir_p!(Path.join(o[:home], ".codex/config.toml"))

      assert {:ok, %{changes: []}} = InstallMcp.migrate(o)
      assert File.read!(Path.join(project, ".mcp.json")) == "{not json"
    end

    test "rejects an invalid or identical server name", ctx do
      o = host(ctx)
      assert {:error, _} = InstallMcp.migrate(Keyword.put(o, :from, "bad name!"))
      assert {:error, _} = InstallMcp.migrate(Keyword.merge(o, from: "archeto", to: "archeto"))
    end
  end

  describe "run/1" do
    test "needs --migrate; without it the target prints help and exits 1" do
      {_out, err, code} = capture(fn -> InstallMcp.run([]) end)
      assert code == 1
      assert err =~ "--migrate"
    end

    test "rejects an unknown flag" do
      {_out, err, code} = capture(fn -> InstallMcp.run(["--migrate", "--bogus"]) end)
      assert code == 1
      assert err =~ "--bogus"
    end

    test "--json prints one object", ctx do
      o = seed!(host(ctx))
      Process.put(:install_mcp_host, o)
      {out, _err, 0} = capture(fn -> InstallMcp.run(["--migrate", "--json"]) end)
      assert %{"from" => "wardmast", "to" => "archeto", "changes" => [_ | _]} = Jason.decode!(out)
    end

    test "text output names each rewritten file, then says so when there is nothing left", ctx do
      o = seed!(host(ctx))
      Process.put(:install_mcp_host, o)

      {out, _err, 0} = capture(fn -> InstallMcp.run(["--migrate"]) end)
      assert out =~ ".mcp.json"
      assert out =~ "config.toml"
      assert out =~ "Restart"

      {out, _err, 0} = capture(fn -> InstallMcp.run(["--migrate"]) end)
      assert out =~ "Nothing to migrate"
    end
  end

  # -- helpers ------------------------------------------------------------------

  defp files(o) do
    [project] = o[:project_dirs]

    [
      Path.join(project, ".mcp.json"),
      Path.join(project, ".claude/settings.local.json"),
      Path.join(o[:home], ".codex/config.toml"),
      Path.join(o[:home], ".claude/settings.json")
    ]
  end

  defp snapshot(o) do
    for f <- files(o), File.regular?(f), into: %{}, do: {Path.basename(f), File.read!(f)}
  end

  defp normalise(snap) do
    Map.new(snap, fn {name, body} ->
      case Jason.decode(body) do
        {:ok, decoded} -> {name, decoded}
        _ -> {name, body}
      end
    end)
  end
end
