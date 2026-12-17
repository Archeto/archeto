defmodule ArchetoCli.Cmd.Install do
  @moduledoc """
  `arb install <target>` — install Wardmast's local artifacts.

      arb install cli       [--json]
                            build and install the CLI escript to ~/.local/bin/arb.
      arb install service   [--system] [--uninstall] [--json]
                            install a systemd unit so the stack starts at boot
                            (ExecStart=arb server start). --uninstall removes it.
      arb install mcp       --migrate [--from wardmast] [--to archeto] [--project-dir DIR]... [--dry-run] [--json]
                            rename the MCP server in .mcp.json, Codex config.toml and
                            .claude allowlists (idempotent; --from archeto --to wardmast rolls back).
  """

  alias ArchetoCli.{Cmd, Output}

  def run(argv) do
    case argv do
      ["cli" | rest] ->
        Cmd.InstallCli.run(rest)

      ["service" | rest] ->
        Cmd.InstallService.run(rest)

      ["mcp" | rest] ->
        Cmd.InstallMcp.run(rest)

      ["--help" | _] ->
        IO.puts(@moduledoc)

      ["-h" | _] ->
        IO.puts(@moduledoc)

      [] ->
        Output.die("install requires a target", "targets: cli, service, mcp")

      [unknown | _] ->
        Output.die("unknown install target: #{unknown}", "targets: cli, service, mcp")
    end
  end
end
