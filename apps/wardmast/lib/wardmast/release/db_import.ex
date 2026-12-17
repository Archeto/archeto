defmodule Wardmast.Release.DbImport do
  @moduledoc """
  Move a SQLite install into Postgres (PG-8, bd-88j3e1; design bd-d13eer section 5).
  Run with the **Postgres** release, the SQLite server **stopped**, against a
  Postgres database already migrated to this release's head and still empty:

      WARDMAST_IMPORT_SQLITE=/path/arbiter.sqlite3 bin/wardmast eval "Wardmast.Release.DbImport.eval_from_env()"

  (or `arb server db import-sqlite --from /path/arbiter.sqlite3`, which runs that
  against the installed release). The runbook is `docs/sqlite-to-postgres-import.md`.

  ## What it does, in order

    1. **Preflight** (`Wardmast.Release.DbImport.Preflight`), fail closed: Postgres
       build, a plain SQLite file, nothing else holding it, `integrity_check`
       clean, `schema_migrations` exactly this release's SQLite history, the target
       exactly its Postgres history and empty, the role able to turn the triggers
       off, every file table/column known to the schema, no NULL a `NOT NULL`
       column cannot take, no row with a foreign key pointing nowhere. All the
       failures are reported together.
    2. A **`Wardmast.Release.Backup` snapshot** of the SQLite file (skipped for a
       dry run).
    3. The **copy** (`Wardmast.Release.DbImport.Copy`): dependency order, batched,
       resumable per table, with the `ticket_transitions` triggers off. Cloak
       ciphertext is copied byte for byte, so the same `WARDMAST_CLOAK_KEY`
       decrypts it.
    4. **Verification** (`Wardmast.Release.DbImport.Verify`): row counts,
       per-table checksums, the `ticket_transitions` count, foreign keys, a
       Cloak decrypt, a boot smoke. The import is a success only if all pass.

  `dry_run: true` does all of it into a throw-away database on the same server,
  which is dropped before the call returns (`Wardmast.Release.DbImport.Scratch`).
  The SQLite file is never written to, and a real run never touches an existing
  Postgres database unless it is empty (or is the partial result of an earlier
  run of this tool: `resume:` continues it, `reset:` clears it).

  ## Options

    * `:source` (required) — the SQLite file.
    * `:target` — Postgrex connection options; default is `Wardmast.Repo`'s
      configuration (`DATABASE_URL` and friends).
    * `:dry_run`, `:resume`, `:reset` — booleans.
    * `:backup` — `false` skips the snapshot; `:backup_dir` where it goes
      (default `<data home>/snapshots`).
    * `:batch_size` — rows per transaction (default 1000).
    * `:progress` — `fun.(event)` for per-table progress.
    * `:flavour` — test seam for the build flavour.
  """

  alias Wardmast.Release.Backup
  alias Wardmast.Release.DbImport.Copy
  alias Wardmast.Release.DbImport.Preflight
  alias Wardmast.Release.DbImport.Scratch
  alias Wardmast.Release.DbImport.Smoke
  alias Wardmast.Release.DbImport.Target
  alias Wardmast.Release.DbImport.Verify

  @type report :: %{
          ok: boolean(),
          dry_run: boolean(),
          source: String.t(),
          backup: String.t() | nil,
          tables: [map()],
          checks: [Verify.check()],
          checksums: map(),
          rows: non_neg_integer(),
          defaulted: [map()]
        }

  @type error ::
          {:refused, [Preflight.failure()]}
          | {:verification_failed, report()}
          | {:copy_failed, term()}
          | {:backup_failed, term()}
          | {:scratch_database, term()}
          | {:target_unreachable, term()}

  @doc "Run the import. See the moduledoc for the options."
  @spec run(keyword()) :: {:ok, report()} | {:error, error()}
  def run(opts) do
    source = Keyword.fetch!(opts, :source)
    target = Keyword.get_lazy(opts, :target, &repo_options/0)

    if Keyword.get(opts, :dry_run, false) do
      dry_run(source, target, opts)
    else
      import_into(source, target, opts)
    end
  end

  @doc "`Wardmast.Repo`'s connection options (what `DATABASE_URL` resolved to)."
  @spec repo_options() :: keyword()
  def repo_options do
    Application.load(:wardmast)
    Application.get_env(:wardmast, Wardmast.Repo, [])
  end

  # ---- the two modes --------------------------------------------------------------

  defp dry_run(source, target, opts) do
    case Wardmast.DbFlavour.require_postgres(
           "The SQLite to Postgres import",
           Keyword.get(opts, :flavour, Wardmast.DbFlavour.current())
         ) do
      :ok ->
        Scratch.with_database(target, fn scratch ->
          import_into(
            source,
            scratch,
            opts |> Keyword.put(:backup, false) |> Keyword.put(:dry_run, true)
          )
        end)

      {:error, {:sqlite_flavour, message}} ->
        {:error, {:refused, [%{check: :flavour, message: message}]}}
    end
  end

  defp import_into(source, target, opts) do
    case Target.connect(target) do
      {:ok, pg} ->
        try do
          do_import(source, pg, target, opts)
        after
          GenServer.stop(pg)
        end

      {:error, reason} ->
        {:error, {:target_unreachable, safe_reason(reason)}}
    end
  end

  defp do_import(source, pg, target, opts) do
    started = System.monotonic_time(:millisecond)

    with {:ok, plan} <- preflight(source, pg, opts),
         {:ok, backup} <- backup(source, opts),
         :ok <- maybe_reset(pg, plan, opts),
         {:ok, summaries} <- copy(source, pg, plan, opts) do
      {checks, detail} = Verify.run(source, pg, plan, smoke: fn -> Smoke.run(target) end)

      report = %{
        ok: Verify.ok?(checks),
        dry_run: Keyword.get(opts, :dry_run, false),
        source: source,
        backup: backup,
        tables: Enum.map(summaries, &table_report(&1, detail)),
        checks: checks,
        checksums: detail.checksums,
        rows: summaries |> Enum.map(& &1.rows) |> Enum.sum(),
        defaulted:
          for(
            {{table, column}, n} <- plan.defaulted,
            do: %{table: table, column: column, rows: n}
          ),
        duration_ms: System.monotonic_time(:millisecond) - started
      }

      finish(pg, report)
    end
  end

  defp preflight(source, pg, opts) do
    case Preflight.run(source, pg, Keyword.take(opts, [:flavour, :resume, :reset])) do
      {:ok, plan} -> {:ok, plan}
      {:error, failures} -> {:error, {:refused, failures}}
    end
  end

  defp backup(source, opts) do
    if Keyword.get(opts, :backup, true) do
      dir =
        Keyword.get_lazy(opts, :backup_dir, fn ->
          Path.join(Wardmast.Env.data_home(), "snapshots")
        end)

      stamp = DateTime.utc_now() |> Calendar.strftime("%Y%m%dT%H%M%SZ")
      dest = Path.join(dir, "wardmast-pre-pgimport-#{stamp}.sqlite3")

      case Backup.take(source, dest, nil, flavour: :sqlite) do
        {:ok, %{path: path}} -> {:ok, path}
        {:error, reason} -> {:error, {:backup_failed, reason}}
      end
    else
      {:ok, nil}
    end
  end

  defp maybe_reset(pg, plan, opts) do
    if Keyword.get(opts, :reset, false), do: Copy.reset(pg, plan.tables), else: :ok
  end

  defp copy(source, pg, plan, opts) do
    case Copy.run(source, pg, plan, Keyword.take(opts, [:batch_size, :progress])) do
      {:ok, summaries} -> {:ok, summaries}
      {:error, reason} -> {:error, {:copy_failed, safe_reason(reason)}}
    end
  end

  defp finish(pg, %{ok: true} = report) do
    Copy.finish(pg)
    {:ok, report}
  end

  defp finish(_pg, report), do: {:error, {:verification_failed, report}}

  defp table_report(%{table: name, rows: rows, resumed: resumed}, detail) do
    %{
      table: name,
      rows: rows,
      resumed: resumed,
      checksum: get_in(detail, [:checksums, name, :target])
    }
  end

  # An error struct's message may quote a parameter; keep the class and message only.
  defp safe_reason(%{__exception__: true} = error), do: Exception.message(error)

  defp safe_reason({tag, table, column, rowid, reason}) when tag == :convert,
    do: {tag, table, column, rowid, reason}

  defp safe_reason(other), do: other

  # ---- bin/wardmast eval entrypoint -----------------------------------------------------

  @doc """
  The `bin/wardmast eval` entrypoint. Reads `WARDMAST_IMPORT_SQLITE` (required),
  `WARDMAST_IMPORT_DRY_RUN`, `_RESUME`, `_RESET` (`1`/`true`), `_BACKUP` (`0`
  skips it) and `_BACKUP_DIR`; prints one JSON line (progress goes to stderr) and
  halts non-zero on a refusal or a failure.
  """
  @spec eval_from_env() :: no_return()
  def eval_from_env do
    source = Wardmast.Env.get("WARDMAST_IMPORT_SQLITE")

    result =
      if is_binary(source) and source != "" do
        start_apps()
        run(eval_options(Path.expand(source)))
      else
        {:error,
         {:refused, [%{check: :missing_env, message: "WARDMAST_IMPORT_SQLITE is not set"}]}}
      end

    emit(result)
  end

  defp eval_options(source) do
    base = [
      source: source,
      dry_run: flag("WARDMAST_IMPORT_DRY_RUN"),
      resume: flag("WARDMAST_IMPORT_RESUME"),
      reset: flag("WARDMAST_IMPORT_RESET"),
      backup: Wardmast.Env.get("WARDMAST_IMPORT_BACKUP") != "0",
      progress: &progress/1
    ]

    case Wardmast.Env.get("WARDMAST_IMPORT_BACKUP_DIR") do
      dir when is_binary(dir) and dir != "" -> Keyword.put(base, :backup_dir, dir)
      _ -> base
    end
  end

  defp start_apps do
    Application.load(:wardmast)

    Enum.each(
      [:crypto, :ssl, :postgrex, :ecto_sql, :ash, :ash_postgres, :exqlite],
      &Application.ensure_all_started/1
    )
  end

  defp flag(name), do: Wardmast.Env.get(name) in ["1", "true", "yes"]

  defp progress({:table_start, table}), do: IO.puts(:stderr, "copying #{table}")
  defp progress({:table_done, table, rows}), do: IO.puts(:stderr, "  #{table}: #{rows} rows")
  defp progress({:table_skipped, table}), do: IO.puts(:stderr, "  #{table}: already copied")
  defp progress(_), do: :ok

  @spec emit({:ok, term()} | {:error, term()}) :: no_return()
  defp emit({:ok, report}) do
    IO.puts(Jason.encode!(%{ok: true, report: encode(report)}))
    System.halt(0)
  end

  defp emit({:error, reason}) do
    IO.puts(Jason.encode!(%{ok: false, error: encode(reason)}))
    System.halt(1)
  end

  # Terms (tuples, atoms-as-values, structs) into JSON-safe data.
  defp encode(%{__struct__: _} = struct), do: struct |> inspect()
  defp encode(map) when is_map(map), do: Map.new(map, fn {k, v} -> {to_string(k), encode(v)} end)
  defp encode(list) when is_list(list), do: Enum.map(list, &encode/1)
  defp encode(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> Enum.map(&encode/1)
  defp encode(value) when is_atom(value) or is_number(value) or is_binary(value), do: value
  defp encode(other), do: inspect(other)
end
