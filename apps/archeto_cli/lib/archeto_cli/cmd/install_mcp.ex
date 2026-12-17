defmodule ArchetoCli.Cmd.InstallMcp do
  @moduledoc """
  `archeto install mcp --migrate [--from NAME] [--to NAME] [--project-dir DIR]... [--dry-run] [--json]`
  — move an operator's MCP client configuration to the current server name.

  The MCP server name (`archeto`, `wardmast` before the rename, `arbiter` before that)
  is a key in the operator's own client config, so the server cannot shim it: a
  coordinator session that still names `wardmast` keeps its old tool prefix
  (`mcp__wardmast__*`) and its old allowlist. This command rewrites the three places
  that carry it:

    * **`.mcp.json`** in each project directory: the `mcpServers.<from>` key becomes
      `<to>`. If both exist, the old one is dropped and the new one kept.
    * **Codex `config.toml`** (`$CODEX_HOME`, else `~/.codex`): the `[mcp_servers.<from>]`
      table and its sub-tables are renamed. Only table names move; values are the
      operator's. A file that already has both tables is left alone and reported.
    * **`.claude` settings** (`settings.json` and `settings.local.json`, in `~/.claude`
      and in each project's `.claude`): `mcp__<from>__*` entries in the
      `permissions.allow` / `deny` / `ask` lists, and `<from>` in
      `enabledMcpjsonServers` / `disabledMcpjsonServers`.

  `--from` defaults to `wardmast` and `--to` to `archeto`. It is idempotent (a second
  run finds nothing), and its own inverse: `--from archeto --to wardmast` rolls the
  change back. `--from arbiter` migrates an install that never left the first name.
  `--project-dir` may repeat (default: the current directory); `--dry-run` reports
  without writing. Generated worker configs need none of this: they are written fresh
  with the current name on every spawn. `archeto doctor` lists what is left behind.

  Restart any running coordinator session afterwards: its MCP tool prefix changes with
  the server name.
  """

  alias ArchetoCli.{ArgParser, Output}

  @default_from "wardmast"
  @default_to "archeto"
  @name_re ~r/\A[A-Za-z0-9][A-Za-z0-9_-]*\z/
  @switches [
    migrate: :boolean,
    from: :string,
    to: :string,
    project_dir: [:string, :keep],
    dry_run: :boolean,
    json: :boolean
  ]

  @type change :: %{file: String.t(), kind: String.t(), detail: String.t()}
  @type report :: %{
          from: String.t(),
          to: String.t(),
          dry_run: boolean(),
          changes: [change()],
          conflicts: [String.t()]
        }

  @spec run([String.t()]) :: :ok | no_return()
  def run(argv) do
    if Output.help?(argv) do
      IO.puts(@moduledoc)
    else
      {opts, _rest, mode} =
        ArgParser.parse(argv,
          command: "archeto install mcp",
          strict: @switches
        )

      unless opts[:migrate] do
        Output.die(
          "install mcp needs --migrate",
          "run `archeto install mcp --migrate` to rename the MCP server in your client configs " <>
            "(`--help` for details)"
        )
      end

      migrate_opts =
        host(opts)
        |> Keyword.merge(
          from: opts[:from] || @default_from,
          to: opts[:to] || @default_to,
          dry_run: opts[:dry_run] || false
        )

      case migrate(migrate_opts) do
        {:ok, report} -> emit(mode, report)
        {:error, msg} -> Output.die(msg)
      end
    end
  end

  # Where to look: tests inject a fake host through the process dictionary.
  defp host(opts) do
    case Process.get(:install_mcp_host) do
      host when is_list(host) ->
        host

      _ ->
        dirs =
          case Keyword.get_values(opts, :project_dir) do
            [] -> [File.cwd!()]
            dirs -> Enum.map(dirs, &Path.expand/1)
          end

        [home: System.user_home!(), project_dirs: dirs]
    end
  end

  @doc """
  Rewrite the configs under `:home` and each of `:project_dirs` (plus `:codex_home`,
  default `$CODEX_HOME` or `<home>/.codex`) from server name `:from` to `:to`.
  `dry_run: true` reports the same changes without writing.
  """
  @spec migrate(keyword()) :: {:ok, report()} | {:error, String.t()}
  def migrate(opts) do
    from = Keyword.get(opts, :from, @default_from)
    to = Keyword.get(opts, :to, @default_to)
    home = Keyword.fetch!(opts, :home)
    projects = Keyword.get(opts, :project_dirs, [])
    dry_run? = Keyword.get(opts, :dry_run, false)

    codex_home = Keyword.get_lazy(opts, :codex_home, fn -> default_codex_home(home) end)

    cond do
      not (Regex.match?(@name_re, from) and Regex.match?(@name_re, to)) ->
        {:error, "server names must be letters, digits, `_` or `-` (got #{from} -> #{to})"}

      from == to ->
        {:error, "--from and --to are the same name (#{from})"}

      true ->
        ctx = %{from: from, to: to, dry_run?: dry_run?}

        results =
          Enum.map(Enum.uniq(projects), &project_file(&1, ".mcp.json", ctx, &1)) ++
            [codex_file(Path.join(codex_home, "config.toml"), ctx)] ++
            Enum.flat_map(settings_dirs(home, projects), &settings_files(&1, ctx))

        {:ok,
         %{
           from: from,
           to: to,
           dry_run: dry_run?,
           changes: for({:changed, c} <- results, do: c),
           conflicts: for({:conflict, msg} <- results, do: msg)
         }}
    end
  end

  defp default_codex_home(home) do
    case System.get_env("CODEX_HOME") do
      dir when is_binary(dir) and dir != "" -> dir
      _ -> Path.join(home, ".codex")
    end
  end

  # -- .mcp.json ----------------------------------------------------------------------

  defp project_file(dir, name, ctx, _dir) do
    path = Path.join(dir, name)

    rewrite_json(path, ctx, "mcp-json", fn doc ->
      case doc do
        %{"mcpServers" => %{} = servers} -> rename_server(doc, servers, ctx)
        _ -> :unchanged
      end
    end)
  end

  defp rename_server(doc, servers, %{from: from, to: to}) do
    case Map.pop(servers, from) do
      {nil, _} ->
        :unchanged

      {value, rest} ->
        {servers, detail} =
          if Map.has_key?(rest, to),
            do: {rest, "dropped `#{from}` (`#{to}` already present)"},
            else: {Map.put(rest, to, value), "`#{from}` -> `#{to}`"}

        {:ok, Map.put(doc, "mcpServers", servers), detail}
    end
  end

  # -- .claude settings ---------------------------------------------------------------

  defp settings_dirs(home, projects) do
    Enum.uniq([Path.join(home, ".claude") | Enum.map(projects, &Path.join(&1, ".claude"))])
  end

  defp settings_files(dir, ctx) do
    for file <- ["settings.json", "settings.local.json"] do
      rewrite_json(Path.join(dir, file), ctx, "claude-settings", &rename_settings(&1, ctx))
    end
  end

  defp rename_settings(doc, %{from: from, to: to}) do
    prefix = "mcp__#{from}__"
    bare = "mcp__#{from}"
    new_prefix = "mcp__#{to}__"

    {permissions, n_entries} =
      rename_permissions(Map.get(doc, "permissions"), {prefix, bare, new_prefix, to})

    {doc, n_servers} =
      Enum.reduce(["enabledMcpjsonServers", "disabledMcpjsonServers"], {doc, 0}, fn key, acc ->
        rename_server_list(acc, key, from, to)
      end)

    if n_entries + n_servers == 0 do
      :unchanged
    else
      doc = if is_map(permissions), do: Map.put(doc, "permissions", permissions), else: doc

      {:ok, doc,
       "#{n_entries} allowlist entr#{if n_entries == 1, do: "y", else: "ies"} " <>
         "(mcp__#{from}__* -> mcp__#{to}__*), #{n_servers} server list(s)"}
    end
  end

  defp rename_permissions(permissions, names) when is_map(permissions) do
    Enum.reduce(["allow", "deny", "ask"], {permissions, 0}, fn list, {perms, n} ->
      case perms[list] do
        entries when is_list(entries) ->
          {new, count} = rename_entries(entries, names)
          {Map.put(perms, list, new), n + count}

        _ ->
          {perms, n}
      end
    end)
  end

  defp rename_permissions(permissions, _names), do: {permissions, 0}

  defp rename_server_list({doc, n}, key, from, to) do
    case doc[key] do
      names when is_list(names) ->
        if from in names do
          new = names |> Enum.map(&if(&1 == from, do: to, else: &1)) |> Enum.uniq()
          {Map.put(doc, key, new), n + 1}
        else
          {doc, n}
        end

      _ ->
        {doc, n}
    end
  end

  defp rename_entries(entries, {prefix, bare, new_prefix, to}) do
    {new, count} =
      Enum.map_reduce(entries, 0, fn
        entry, n when is_binary(entry) ->
          cond do
            String.starts_with?(entry, prefix) ->
              {new_prefix <> String.replace_prefix(entry, prefix, ""), n + 1}

            entry == bare ->
              {"mcp__#{to}", n + 1}

            true ->
              {entry, n}
          end

        entry, n ->
          {entry, n}
      end)

    {Enum.uniq(new), count}
  end

  # -- shared JSON rewrite ------------------------------------------------------------

  defp rewrite_json(path, ctx, kind, fun) do
    with {:ok, body} <- File.read(path),
         {:ok, %{} = doc} <- Jason.decode(body),
         {:ok, new, detail} <- fun.(doc) do
      write(path, Jason.encode!(new, pretty: true) <> "\n", ctx)
      {:changed, %{file: path, kind: kind, detail: detail}}
    else
      _ -> :skip
    end
  end

  # -- Codex config.toml --------------------------------------------------------------

  defp codex_file(path, %{from: from, to: to} = ctx) do
    with {:ok, body} <- File.read(path),
         true <- table?(body, from) do
      if table?(body, to) do
        {:conflict,
         "#{path} has both [mcp_servers.#{from}] and [mcp_servers.#{to}]; left as it is " <>
           "(delete one by hand)"}
      else
        new = rename_tables(body, from, to)
        write(path, new, ctx)

        {:changed,
         %{
           file: path,
           kind: "codex-config",
           detail: "[mcp_servers.#{from}] -> [mcp_servers.#{to}]"
         }}
      end
    else
      _ -> :skip
    end
  end

  # A `[mcp_servers.<name>]` header, or one of its sub-tables, at the start of a line.
  defp table_re(name),
    do: ~r/^(\s*\[\s*mcp_servers\s*\.\s*)("?)#{Regex.escape(name)}\2(\s*[\].])/m

  defp table?(body, name), do: Regex.match?(table_re(name), body)

  defp rename_tables(body, from, to),
    do: Regex.replace(table_re(from), body, "\\g{1}\\g{2}#{to}\\g{2}\\g{3}")

  # -- output -------------------------------------------------------------------------

  defp write(_path, _body, %{dry_run?: true}), do: :ok

  defp write(path, body, _ctx) do
    tmp = path <> ".archeto-new"

    with :ok <- File.write(tmp, body),
         :ok <- copy_mode(path, tmp),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, reason} ->
        _ = File.rm(tmp)
        Output.die("could not rewrite #{path}: #{:file.format_error(reason)}")
    end
  end

  defp copy_mode(from, to) do
    case File.stat(from) do
      {:ok, %File.Stat{mode: mode}} -> File.chmod(to, mode)
      _ -> :ok
    end
  end

  defp emit(:json, report), do: IO.puts(Jason.encode!(report))

  defp emit(:text, %{changes: [], conflicts: conflicts} = report) do
    IO.puts(
      "Nothing to migrate: no `#{report.from}` MCP server or mcp__#{report.from}__* entries found."
    )

    Enum.each(conflicts, &IO.puts("  conflict: #{&1}"))
  end

  defp emit(:text, report) do
    verb = if report.dry_run, do: "Would rewrite", else: "Rewrote"

    Enum.each(report.changes, fn c ->
      IO.puts("#{verb} #{c.file}: #{c.detail}")
    end)

    Enum.each(report.conflicts, &IO.puts("  conflict: #{&1}"))

    unless report.dry_run do
      IO.puts(
        "Restart any running coordinator session: its MCP tool prefix is now mcp__#{report.to}__*."
      )
    end
  end
end
