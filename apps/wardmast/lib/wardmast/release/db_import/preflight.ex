defmodule Wardmast.Release.DbImport.Preflight do
  @moduledoc """
  The checks the SQLite -> Postgres import runs before it writes anything
  (PG-8, bd-88j3e1). Every one fails closed: a failure is a refusal, never a
  warning, and the import does not start.

  Each failure is `%{check: atom, message: String.t()}`. The checks:

    * `:flavour` — this is the SQLite build; the import needs the Postgres one.
    * `:source_missing` / `:source_empty` — no database at the path.
    * `:sqlcipher` — the file is SQLCipher-encrypted. Exqlite here reads plain
      SQLite; decrypt it first (`Wardmast.Release.DbEncrypt.main(:decrypt)`).
    * `:server_running` — another connection holds the file.
    * `:integrity` — `PRAGMA integrity_check` is not clean.
    * `:schema_not_at_head` — the file's `schema_migrations` is not exactly the
      versions this release's SQLite history (`Wardmast.Migrations.Paths`) has.
    * `:target_unreachable`, `:target_not_migrated`, `:target_ahead` — the
      Postgres side is not connectable, or not at exactly this release's head.
    * `:target_not_empty` — a table already has rows; `:import_in_progress`,
      `:source_changed`, `:progress_mismatch` — a previous run's leftovers.
    * `:replication_role` — the role may not `SET session_replication_role`
      (needed to stop the `ticket_transitions` triggers firing during the copy).
    * `:schema_mismatch` — a table or column on one side the other does not have,
      a type the importer cannot convert, a table without a `rowid`.
    * `:null_violation` — NULLs in a column that is `NOT NULL` in Postgres and has
      no constant default to stand in.
    * `:orphans` — rows whose foreign key points at nothing.

  A refusal that makes later checks meaningless (no file, a SQLCipher file) stops
  there; otherwise every failing check is reported together.
  """

  alias Wardmast.DbFlavour
  alias Wardmast.Migrations.Paths
  alias Wardmast.Release.DbImport.Source
  alias Wardmast.Release.DbImport.Target

  @progress_table "wardmast_import_progress"

  @type failure :: %{check: atom(), message: String.t()}
  @type plan :: %{
          tables: [Target.table()],
          fks: [Target.fk()],
          source_tables: %{String.t() => [String.t()]},
          stats: %{String.t() => {non_neg_integer(), non_neg_integer()}},
          fingerprint: String.t(),
          defaulted: %{{String.t(), String.t()} => non_neg_integer()},
          progress: %{String.t() => map()}
        }

  @doc "The importer's progress table in the target."
  @spec progress_table() :: String.t()
  def progress_table, do: @progress_table

  @doc """
  Run every check. `source` is the SQLite path, `pg` a connected Postgrex pid.
  Options: `:flavour`, `:resume`, `:reset`. `{:ok, plan}` with what the copy needs,
  or `{:error, [failure]}`.
  """
  @spec run(String.t(), pid(), keyword()) :: {:ok, plan()} | {:error, [failure()]}
  def run(source, pg, opts \\ []) do
    with :ok <- stage_a(source, opts),
         :ok <- stage_b(source, pg, opts) do
      stage_c(source, pg, opts)
    end
  end

  # ---- stage A: nothing to read -------------------------------------------

  defp stage_a(source, opts) do
    flavour = Keyword.get(opts, :flavour, DbFlavour.current())

    with :ok <- flavour_check(flavour), do: file_check(source)
  end

  defp flavour_check(flavour) do
    case DbFlavour.require_postgres("The SQLite to Postgres import", flavour) do
      :ok -> :ok
      {:error, {:sqlite_flavour, message}} -> refuse(:flavour, message)
    end
  end

  defp file_check(source) do
    case Source.file_state(source) do
      :plaintext ->
        :ok

      :missing ->
        refuse(:source_missing, "no SQLite database at #{source}")

      :empty ->
        refuse(:source_empty, "#{source} is empty (0 bytes); nothing to import")

      :encrypted ->
        refuse(
          :sqlcipher,
          "#{source} is SQLCipher-encrypted. Decrypt it first " <>
            "(bin/wardmast eval \"Wardmast.Release.DbEncrypt.main(:decrypt)\" with the SQLite " <>
            "release and WARDMAST_DB_KEY set), then import the plaintext copy."
        )
    end
  end

  # ---- stage B: the file and the target as wholes ---------------------------

  defp stage_b(source, pg, opts) do
    in_use = server_check(source)

    failures =
      in_use ++
        if(in_use == [], do: integrity_check(source) ++ head_check(source), else: []) ++
        target_checks(pg, opts)

    if failures == [], do: :ok, else: {:error, failures}
  end

  defp server_check(source) do
    case Source.in_use?(source) do
      {:ok, false} ->
        []

      {:ok, true} ->
        [
          failure(
            :server_running,
            "another process has #{source} open: stop the Wardmast server that uses it " <>
              "(systemctl --user stop wardmast) and run the import again"
          )
        ]

      {:error, reason} ->
        [failure(:source_unreadable, "could not open #{source}: #{inspect(reason)}")]
    end
  end

  defp integrity_check(source) do
    case Source.integrity_check(source) do
      :ok ->
        []

      {:error, reason} ->
        [failure(:integrity, "PRAGMA integrity_check on #{source}: #{inspect(reason)}")]
    end
  end

  defp head_check(source) do
    case Source.open(source) do
      {:ok, conn} ->
        try do
          expected = expected_versions(:sqlite)
          actual = Source.versions(conn)
          version_failures(:schema_not_at_head, "the SQLite database", actual, expected)
        after
          Source.close(conn)
        end

      {:error, reason} ->
        [failure(:source_unreadable, "could not open #{source}: #{inspect(reason)}")]
    end
  end

  @doc "The migration versions `flavour`'s history on disk defines."
  @spec expected_versions(:sqlite | :postgres) :: [integer()]
  def expected_versions(flavour) do
    flavour
    |> Paths.for_flavour()
    |> Enum.flat_map(&Path.wildcard(Path.join(&1, "*.exs")))
    |> Enum.map(fn file ->
      file |> Path.basename() |> String.split("_", parts: 2) |> hd() |> String.to_integer()
    end)
    |> Enum.sort()
  end

  defp version_failures(check, what, actual, expected) do
    missing = expected -- actual
    extra = actual -- expected

    cond do
      missing != [] ->
        [
          failure(
            check,
            "#{what} is not at head: #{length(missing)} migration(s) from this release have not run " <>
              "(oldest missing: #{hd(missing)}). Start the release that owns it once, or migrate it, then import."
          )
        ]

      extra != [] ->
        [
          failure(
            ahead_check(check),
            "#{what} has #{length(extra)} migration(s) this release does not know " <>
              "(newest: #{List.last(extra)}); run the import from the release that matches it"
          )
        ]

      true ->
        []
    end
  end

  defp ahead_check(:schema_not_at_head), do: :schema_not_at_head
  defp ahead_check(:target_not_migrated), do: :target_ahead

  defp target_checks(pg, opts) do
    case Target.versions(pg) do
      [] ->
        [
          failure(
            :target_not_migrated,
            "the Postgres database has no schema_migrations: migrate it first " <>
              "(bin/wardmast eval Wardmast.Release.migrate)"
          )
        ]

      versions ->
        case version_failures(
               :target_not_migrated,
               "the Postgres database",
               versions,
               expected_versions(:postgres)
             ) do
          [] -> replication_check(pg) ++ progress_failures(pg, opts)
          failures -> failures
        end
    end
  end

  defp replication_check(pg) do
    result =
      Postgrex.transaction(pg, fn conn ->
        case Postgrex.query(conn, "SET LOCAL session_replication_role = replica", []) do
          {:ok, _} -> :ok
          {:error, error} -> {:error, error}
        end
      end)

    case result do
      {:ok, :ok} ->
        []

      {:ok, {:error, error}} ->
        [replication_failure(error)]

      {:error, error} ->
        [replication_failure(error)]
    end
  end

  defp replication_failure(error) do
    failure(
      :replication_role,
      "the database role cannot SET session_replication_role (#{Exception.message(error)}). " <>
        "The import needs it so the ticket_transitions triggers do not duplicate rows; " <>
        "run it as a superuser, or GRANT SET ON PARAMETER session_replication_role (Postgres 15+)"
    )
  end

  # ---- the target's leftovers: empty, or a resumable earlier run ---------------

  defp progress_failures(pg, opts) do
    progress = load_progress(pg)
    tables = Target.tables(pg, [@progress_table])

    cond do
      progress == :none and Keyword.get(opts, :reset, false) ->
        [
          failure(
            :nothing_to_reset,
            "--reset only clears a partial import; the Postgres database has none"
          )
        ]

      progress == :none ->
        non_empty_failures(pg, tables)

      Keyword.get(opts, :reset, false) ->
        []

      not Keyword.get(opts, :resume, false) ->
        [
          failure(
            :import_in_progress,
            "an earlier import left #{@progress_table} in the Postgres database: " <>
              "re-run with --resume to continue it, or --reset to clear it and start over"
          )
        ]

      true ->
        progress_mismatches(pg, tables, progress)
    end
  end

  defp load_progress(pg) do
    case Postgrex.query(
           pg,
           "SELECT table_name, last_rowid, rows_copied, done, source_fingerprint FROM #{@progress_table}",
           []
         ) do
      {:ok, %{rows: rows}} ->
        Map.new(rows, fn [name, last, copied, done, fingerprint] ->
          {name, %{last_rowid: last, rows_copied: copied, done: done, fingerprint: fingerprint}}
        end)

      {:error, _} ->
        :none
    end
  end

  defp non_empty_failures(pg, tables) do
    case Enum.filter(tables, &has_rows?(pg, &1.name)) do
      [] ->
        []

      full ->
        [
          failure(
            :target_not_empty,
            "the Postgres database is not empty (rows in: #{Enum.map_join(full, ", ", & &1.name)}). " <>
              "The import only fills a freshly migrated, empty database."
          )
        ]
    end
  end

  defp has_rows?(pg, table),
    do:
      Target.query!(pg, "SELECT EXISTS (SELECT 1 FROM #{Target.quote_ident(table)})") == [[true]]

  defp progress_mismatches(pg, tables, progress) do
    Enum.flat_map(tables, fn %{name: name} ->
      [[count]] = Target.query!(pg, "SELECT count(*) FROM #{Target.quote_ident(name)}")

      case progress do
        %{^name => %{rows_copied: copied}} when copied == count ->
          []

        %{^name => %{rows_copied: copied}} ->
          [failure(:progress_mismatch, "#{name} has #{count} rows, progress says #{copied}")]

        _ when count == 0 ->
          []

        _ ->
          [failure(:target_not_empty, "#{name} has #{count} rows but no import progress")]
      end
    end)
  end

  # ---- stage C: the data -------------------------------------------------------

  defp stage_c(source, pg, opts) do
    {:ok, conn} = Source.open(source)

    try do
      tables = Target.tables(pg, [@progress_table])
      fks = Target.foreign_keys(pg)
      source_tables = Map.new(Source.tables(conn), &{&1, Source.columns(conn, &1)})

      case schema_failures(conn, tables, source_tables) do
        [] -> data_checks(conn, pg, tables, fks, source_tables, opts)
        failures -> {:error, failures}
      end
    after
      Source.close(conn)
    end
  end

  defp data_checks(conn, pg, tables, fks, source_tables, opts) do
    stats = Map.new(Map.keys(source_tables), &{&1, Source.stats(conn, &1)})
    {null_failures, defaulted} = null_checks(conn, tables, source_tables)
    fingerprint = fingerprint(stats)
    progress = pg |> load_progress() |> then(&if(&1 == :none, do: %{}, else: &1))

    failures =
      null_failures ++
        orphan_failures(conn, fks, source_tables) ++ changed_failures(progress, fingerprint, opts)

    if failures == [] do
      {:ok,
       %{
         tables: tables,
         fks: fks,
         source_tables: source_tables,
         stats: stats,
         fingerprint: fingerprint,
         defaulted: defaulted,
         progress: if(Keyword.get(opts, :reset, false), do: %{}, else: progress)
       }}
    else
      {:error, failures}
    end
  end

  # A resumed import must be reading the same file the first run read.
  defp changed_failures(progress, fingerprint, opts) do
    stale = Enum.any?(progress, fn {_table, state} -> state.fingerprint != fingerprint end)

    if stale and not Keyword.get(opts, :reset, false),
      do: [
        failure(
          :source_changed,
          "the SQLite database changed since the import that is being resumed started (row counts differ); use --reset to start over"
        )
      ],
      else: []
  end

  defp fingerprint(stats) do
    stats
    |> Enum.sort()
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp schema_failures(conn, tables, source_tables) do
    target = Map.new(tables, &{&1.name, &1})

    extra_tables =
      for {name, _} <- source_tables, not Map.has_key?(target, name) do
        failure(
          :schema_mismatch,
          "the SQLite table #{name} has no table in Postgres; refusing to drop its data"
        )
      end

    extra_tables ++ Enum.flat_map(tables, &table_failures(conn, &1, source_tables))
  end

  # A target table the file lacks is simply empty after the import: nothing to check.
  defp table_failures(conn, table, source_tables) do
    case Map.fetch(source_tables, table.name) do
      {:ok, source_columns} -> table_failures(conn, table, source_columns, source_tables)
      :error -> []
    end
  end

  defp table_failures(conn, table, source_columns, _source_tables) do
    target_columns = Map.new(table.columns, &{&1.name, &1})

    unknown =
      for name <- source_columns, not Map.has_key?(target_columns, name) do
        failure(:schema_mismatch, "#{table.name}.#{name} exists in SQLite but not in Postgres")
      end

    untyped =
      for %{type: nil} = column <- table.columns do
        failure(
          :schema_mismatch,
          "#{table.name}.#{column.name} has the Postgres type #{column.pg_type}, which the importer cannot convert"
        )
      end

    missing =
      for column <- table.columns,
          column.name not in source_columns,
          not column.identity,
          column.not_null,
          column.default == :none do
        failure(
          :schema_mismatch,
          "#{table.name}.#{column.name} is NOT NULL in Postgres, has no value in SQLite and no constant default"
        )
      end

    no_rowid =
      if source_columns != [] and not Source.rowid?(conn, table.name),
        do: [
          failure(
            :schema_mismatch,
            "#{table.name} has no rowid (WITHOUT ROWID); the import pages by rowid"
          )
        ],
        else: []

    unknown ++ untyped ++ missing ++ no_rowid
  end

  # NULLs in a column Postgres declares NOT NULL: fine where a constant default
  # stands in, otherwise a refusal. One scan per table.
  defp null_checks(conn, tables, source_tables) do
    Enum.reduce(tables, {[], %{}}, fn table, acc ->
      source_columns = Map.get(source_tables, table.name, [])
      checked = Enum.filter(table.columns, &(&1.not_null and &1.name in source_columns))

      if checked == [] do
        acc
      else
        counts = null_counts(conn, table.name, checked)
        checked |> Enum.zip(counts) |> Enum.reduce(acc, &note_nulls(table.name, &1, &2))
      end
    end)
  end

  defp note_nulls(_table, {_column, 0}, acc), do: acc

  defp note_nulls(table, {%{default: :none} = column, n}, {failures, defaulted}),
    do: {[null_failure(table, column.name, n) | failures], defaulted}

  defp note_nulls(table, {column, n}, {failures, defaulted}),
    do: {failures, Map.put(defaulted, {table, column.name}, n)}

  defp null_counts(conn, table, columns) do
    select =
      Enum.map_join(columns, ", ", &"coalesce(sum(#{Source.quote_ident(&1.name)} IS NULL), 0)")

    [counts] = Source.query!(conn, "SELECT #{select} FROM #{Source.quote_ident(table)}")
    counts
  end

  defp null_failure(table, column, n) do
    failure(
      :null_violation,
      "#{table}.#{column} has #{n} NULL row(s) but is NOT NULL in Postgres, with no constant default"
    )
  end

  # Rows whose foreign key points at no row. The foreign keys come from the target's
  # catalogue; SQLite may never have enforced them.
  defp orphan_failures(conn, fks, source_tables) do
    fks
    |> Enum.filter(
      &(Map.has_key?(source_tables, &1.table) and Map.has_key?(source_tables, &1.ref_table))
    )
    |> Enum.flat_map(fn fk ->
      case orphan_count(conn, fk) do
        0 ->
          []

        n ->
          [
            failure(
              :orphans,
              "#{fk.table}(#{Enum.join(fk.columns, ", ")}) has #{n} row(s) pointing at no #{fk.ref_table} row (#{fk.name})"
            )
          ]
      end
    end)
  end

  defp orphan_count(conn, fk) do
    join =
      fk.columns
      |> Enum.zip(fk.ref_columns)
      |> Enum.map_join(" AND ", fn {c, p} ->
        "p.#{Source.quote_ident(p)} = c.#{Source.quote_ident(c)}"
      end)

    not_null = Enum.map_join(fk.columns, " AND ", &"c.#{Source.quote_ident(&1)} IS NOT NULL")

    [[count]] =
      Source.query!(
        conn,
        "SELECT count(*) FROM #{Source.quote_ident(fk.table)} c WHERE #{not_null} AND NOT EXISTS " <>
          "(SELECT 1 FROM #{Source.quote_ident(fk.ref_table)} p WHERE #{join})"
      )

    count
  end

  # ---- helpers -----------------------------------------------------------------

  defp failure(check, message), do: %{check: check, message: message}
  defp refuse(check, message), do: {:error, [failure(check, message)]}
end
