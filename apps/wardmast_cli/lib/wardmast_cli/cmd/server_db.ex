defmodule WardmastCli.Cmd.ServerDb do
  @moduledoc """
  `ward server db import-sqlite` — move a SQLite install into Postgres (PG-8,
  bd-88j3e1). Runbook: `docs/sqlite-to-postgres-import.md`.

      ward server db import-sqlite --from PATH [--dry-run] [--resume | --reset]
                                   [--no-backup] [--release DIR] [--json]

    * `--from PATH` — the SQLite database file to import (required).
    * `--dry-run` — do everything into a throw-away database on the same
      Postgres server, verify, drop it; nothing real is written.
    * `--resume` — continue an import that stopped partway. `--reset` clears that
      partial import and starts over.
    * `--no-backup` — skip the `Wardmast.Release.Backup` snapshot of the SQLite
      file taken before a real import.
    * `--release DIR` — the **Postgres** release whose `bin/wardmast` runs the
      import (default: the `current` release).

  The escript carries no SQLite or Postgres driver, so the work is done by the
  release's own binary (`Wardmast.Release.DbImport.eval_from_env/0`) with the
  service's environment (`wardmast.env`: `DATABASE_URL`, `WARDMAST_CLOAK_KEY`, ...).
  Stop the SQLite server first; the import refuses while the file is in use.

  Exit status is 0 only when the import (or dry run) passed every verification.
  """

  alias WardmastCli.{
    ArgParser,
    Cmd.Doctor,
    Cmd.ReleaseDeploy.Backup,
    Cmd.ReleaseDeploy.ReleaseFiles,
    Cmd.Start,
    Output
  }

  @switches [
    from: :string,
    dry_run: :boolean,
    resume: :boolean,
    reset: :boolean,
    no_backup: :boolean,
    release: :string,
    json: :boolean
  ]

  @eval "Wardmast.Release.DbImport.eval_from_env()"

  @spec run([String.t()]) :: :ok
  def run(argv) do
    cond do
      Output.help?(argv) ->
        IO.puts(@moduledoc)

      match?(["import-sqlite" | _], argv) ->
        import_sqlite(tl(argv))

      true ->
        Output.die("unknown db subcommand", "verbs: import-sqlite")
    end
  end

  defp import_sqlite(argv) do
    {opts, _rest, mode} =
      ArgParser.parse(argv, command: "ward server db import-sqlite", switches: @switches)

    from =
      opts[:from] ||
        Output.die("--from PATH is required", "usage: ward server db import-sqlite --from PATH")

    if opts[:resume] && opts[:reset], do: Output.die("--resume and --reset exclude each other")

    source = Path.expand(from)
    File.regular?(source) || Output.die("no such file: #{source}")

    if Doctor.reachable?() do
      Output.die(
        "the Wardmast server is running",
        "Stop it first (systemctl --user stop wardmast); the import reads the SQLite file while nothing writes to it."
      )
    end

    bin = release_bin(opts[:release])
    service_env = Enum.to_list(Backup.service_env())
    env = service_env ++ import_env(source, opts)

    {out, code} =
      try do
        Start.run_cmd(bin, ["eval", @eval], env: env, stderr_to_stdout: false)
      rescue
        e in ErlangError ->
          {~s({"ok":false,"error":"could not run #{bin}: #{inspect(e.original)}"}), 127}
      end

    # Redact only the service's secrets: not the --from path, which the report names.
    report(Backup.redact(out, service_env), code, mode)
  end

  defp import_env(source, opts) do
    [
      {"WARDMAST_IMPORT_SQLITE", source},
      {"WARDMAST_IMPORT_DRY_RUN", flag(opts[:dry_run])},
      {"WARDMAST_IMPORT_RESUME", flag(opts[:resume])},
      {"WARDMAST_IMPORT_RESET", flag(opts[:reset])},
      {"WARDMAST_IMPORT_BACKUP", if(opts[:no_backup], do: "0", else: "1")}
    ]
  end

  defp flag(true), do: "1"
  defp flag(_), do: "0"

  defp release_bin(nil), do: release_bin(ReleaseFiles.current_link())

  defp release_bin(dir) do
    bin = Path.join(Path.expand(dir), "bin/wardmast")

    if File.regular?(bin),
      do: bin,
      else:
        Output.die(
          "no release binary at #{bin}",
          "Pass --release DIR, the Postgres release's directory."
        )
  end

  # The eval prints one JSON line (progress goes to stderr, which the operator sees).
  defp report(out, code, :json) do
    IO.puts(String.trim(out))
    if code != 0, do: Output.halt(code)
  end

  defp report(out, code, :text) do
    line = out |> String.split("\n", trim: true) |> List.last() |> Kernel.||("")

    case Jason.decode(line) do
      {:ok, %{"ok" => true, "report" => report}} ->
        IO.puts(summary(report))

      {:ok, %{"ok" => false, "error" => error}} ->
        IO.puts(
          :stderr,
          "import failed: " <> inspect(error, limit: :infinity, printable_limit: :infinity)
        )

      _ ->
        IO.puts(:stderr, String.trim(out))
    end

    if code != 0, do: Output.halt(code)
  end

  defp summary(report) do
    checks = Enum.map_join(report["checks"] || [], "\n", &"  #{&1["name"]}: #{&1["status"]}")

    mode =
      if report["dry_run"],
        do: "Dry run passed (scratch database dropped)",
        else: "Import verified"

    backup = if report["backup"], do: "\nSQLite snapshot: #{report["backup"]}", else: ""

    "#{mode}: #{report["rows"]} rows in #{length(report["tables"] || [])} tables.#{backup}\n#{checks}"
  end
end
