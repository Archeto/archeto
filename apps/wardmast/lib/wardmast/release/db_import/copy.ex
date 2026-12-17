defmodule Wardmast.Release.DbImport.Copy do
  @moduledoc """
  The copy step of the SQLite -> Postgres import (PG-8, bd-88j3e1).

  Tables are copied in foreign-key order, each in batches of `:batch_size`
  rows paged by SQLite `rowid`. A batch is one Postgres transaction that inserts
  the rows *and* advances the table's row in `wardmast_import_progress`
  (`last_rowid`, `rows_copied`), so a crash leaves each table at a whole-batch
  boundary and `--resume` continues from there, never duplicating or skipping.

  Inside each transaction `session_replication_role = replica` (`SET LOCAL`, so
  it ends with the transaction). That is what stops the two `issues` triggers
  from also writing `ticket_transitions` rows: the table is copied as data, once.
  It also lets the self-referencing and cyclic foreign keys load in any order;
  the foreign keys are checked afterwards by `Wardmast.Release.DbImport.Verify`.

  Values are converted by `Wardmast.Release.DbImport.Convert` according to the
  target column's type. A NULL in a `NOT NULL` column is replaced by the column's
  constant default (`Preflight` has already refused the ones it cannot fill);
  identity columns the file has no column for (`ticket_transitions.seq`) take
  the row's `rowid`. Ciphertext columns are `bytea`, copied byte for byte.

  After the last table every serial and identity sequence is moved past the
  largest value copied, so the first row the server writes does not collide.
  """

  alias Wardmast.Release.DbImport.Convert
  alias Wardmast.Release.DbImport.Preflight
  alias Wardmast.Release.DbImport.Source
  alias Wardmast.Release.DbImport.Target

  @default_batch 1_000
  @max_params 60_000
  # Before any rowid, negative ones included.
  @min_rowid -9_223_372_036_854_775_808

  @type summary :: %{table: String.t(), rows: non_neg_integer(), resumed: boolean()}

  @doc "The default rows per batch."
  @spec default_batch() :: pos_integer()
  def default_batch, do: @default_batch

  @doc """
  Create the progress table (or, on resume, keep it), then copy every table.
  Returns one summary per table, or `{:error, reason}` — the target keeps what was
  committed so far and the run can be resumed.

  Options: `:batch_size`, `:progress` (a `fun.(event)` called per table).
  """
  @spec run(String.t(), pid(), Preflight.plan(), keyword()) ::
          {:ok, [summary()]} | {:error, term()}
  def run(source, pg, plan, opts \\ []) do
    {:ok, conn} = Source.open(source)

    try do
      ensure_progress_table(pg)
      ordered = Target.dependency_order(plan.tables, plan.fks)

      ordered
      |> Enum.reduce_while({:ok, []}, fn table, {:ok, acc} ->
        case copy_table(conn, pg, table, plan, opts) do
          {:ok, summary} -> {:cont, {:ok, [summary | acc]}}
          {:error, _} = error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, summaries} ->
          reset_sequences(pg, ordered)
          {:ok, Enum.reverse(summaries)}

        error ->
          error
      end
    after
      Source.close(conn)
    end
  end

  @doc "Empty every importable table and drop the progress table (`--reset`)."
  @spec reset(pid(), [Target.table()]) :: :ok
  def reset(pg, tables) do
    names = Enum.map_join(tables, ", ", &Target.quote_ident(&1.name))
    if names != "", do: Target.query!(pg, "TRUNCATE #{names} RESTART IDENTITY CASCADE")
    Target.query!(pg, "DROP TABLE IF EXISTS #{Preflight.progress_table()}")
    :ok
  end

  @doc "Drop the progress table (the import verified)."
  @spec finish(pid()) :: :ok
  def finish(pg) do
    Target.query!(pg, "DROP TABLE IF EXISTS #{Preflight.progress_table()}")
    :ok
  end

  defp ensure_progress_table(pg) do
    Target.query!(pg, """
    CREATE TABLE IF NOT EXISTS #{Preflight.progress_table()} (
      table_name text PRIMARY KEY,
      last_rowid bigint NOT NULL DEFAULT 0,
      rows_copied bigint NOT NULL DEFAULT 0,
      done boolean NOT NULL DEFAULT false,
      source_fingerprint text NOT NULL
    )
    """)
  end

  # ---- one table ----------------------------------------------------------------

  defp copy_table(conn, pg, table, plan, opts) do
    batch = Keyword.get(opts, :batch_size, @default_batch)
    notify = Keyword.get(opts, :progress, fn _ -> :ok end)

    state =
      Map.get(plan.progress, table.name, %{last_rowid: @min_rowid, rows_copied: 0, done: false})

    source_columns = Map.get(plan.source_tables, table.name)

    cond do
      source_columns == nil ->
        {:ok, %{table: table.name, rows: 0, resumed: false}}

      state.done ->
        notify.({:table_skipped, table.name})
        {:ok, %{table: table.name, rows: state.rows_copied, resumed: true}}

      true ->
        notify.({:table_start, table.name})
        spec = spec(table, source_columns, plan)
        resumed = state.rows_copied > 0

        with {:ok, rows} <- copy_batches(conn, pg, spec, plan.fingerprint, batch, state) do
          notify.({:table_done, table.name, rows})
          {:ok, %{table: table.name, rows: rows, resumed: resumed}}
        end
    end
  end

  @doc false
  # The columns the INSERT writes, each with where its value comes from. The
  # verifier compares exactly these.
  @spec spec(Target.table(), [String.t()], map()) :: map()
  def spec(table, source_columns, plan) do
    columns =
      for column <- table.columns, column.name in source_columns or column.identity do
        origin =
          if column.name in source_columns,
            do: {:source, Enum.find_index(source_columns, &(&1 == column.name))},
            else: :rowid

        Map.put(column, :origin, origin)
      end

    %{
      table: table.name,
      columns: columns,
      source_columns: source_columns,
      identity?: Enum.any?(columns, & &1.identity),
      defaulted: plan.defaulted
    }
  end

  defp copy_batches(conn, pg, spec, fingerprint, batch, state) do
    loop(conn, pg, spec, fingerprint, batch, state.last_rowid, state.rows_copied)
  end

  defp loop(conn, pg, spec, fingerprint, batch, last_rowid, copied) do
    case Source.read_batch(conn, spec.table, spec.source_columns, last_rowid, batch) do
      [] ->
        mark_done(pg, spec.table, last_rowid, copied, fingerprint)
        {:ok, copied}

      rows ->
        with {:ok, values} <- convert_rows(spec, rows) do
          new_last = rows |> List.last() |> hd()
          new_copied = copied + length(rows)

          case insert_batch(pg, spec, values, new_last, new_copied, fingerprint) do
            :ok -> loop(conn, pg, spec, fingerprint, batch, new_last, new_copied)
            {:error, reason} -> {:error, {:insert, spec.table, reason}}
          end
        end
    end
  end

  # ---- conversion ---------------------------------------------------------------

  defp convert_rows(spec, rows) do
    rows
    |> Enum.reduce_while({:ok, []}, fn [rowid | raw], {:ok, acc} ->
      case convert_row(spec, rowid, raw) do
        {:ok, row} -> {:cont, {:ok, [row | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      error -> error
    end
  end

  defp convert_row(spec, rowid, raw) do
    spec.columns
    |> Enum.reduce_while({:ok, []}, fn column, {:ok, acc} ->
      case convert_value(column, rowid, raw) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, reason} -> {:halt, {:error, {:convert, spec.table, column.name, rowid, reason}}}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      error -> error
    end
  end

  @doc false
  # The term bound for one column of one row, shared with the verifier so the
  # source side substitutes exactly the defaults the copy did.
  @spec convert_value(map(), integer(), list()) :: {:ok, term()} | {:error, term()}
  def convert_value(%{origin: :rowid}, rowid, _raw), do: {:ok, rowid}

  def convert_value(%{origin: {:source, index}} = column, _rowid, raw) do
    case Enum.at(raw, index) do
      nil -> null_value(column)
      value -> Convert.cast(value, column.type)
    end
  end

  defp null_value(%{not_null: true, default: {:ok, default}}), do: {:ok, default}
  defp null_value(%{not_null: true}), do: {:error, :null_in_not_null_column}
  defp null_value(_column), do: {:ok, nil}

  # ---- writing ------------------------------------------------------------------

  defp insert_batch(pg, spec, rows, last_rowid, copied, fingerprint) do
    per_statement = max(div(@max_params, length(spec.columns)), 1)

    result =
      Postgrex.transaction(
        pg,
        fn conn ->
          Postgrex.query!(conn, "SET LOCAL session_replication_role = replica", [])

          rows
          |> Enum.chunk_every(per_statement)
          |> Enum.each(fn chunk ->
            {sql, params} = insert_statement(spec, chunk)
            Postgrex.query!(conn, sql, params)
          end)

          record_progress(conn, spec.table, last_rowid, copied, false, fingerprint)
        end,
        timeout: :timer.minutes(30)
      )

    case result do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  rescue
    error in Postgrex.Error -> {:error, error}
  end

  defp insert_statement(spec, rows) do
    names = Enum.map_join(spec.columns, ", ", &Target.quote_ident(&1.name))
    width = length(spec.columns)
    override = if spec.identity?, do: " OVERRIDING SYSTEM VALUE", else: ""

    tuples =
      rows
      |> Enum.with_index()
      |> Enum.map_join(", ", fn {_row, row_index} ->
        placeholders =
          spec.columns
          |> Enum.with_index(1)
          |> Enum.map_join(", ", fn {column, position} ->
            "$#{row_index * width + position}::#{column.pg_type}"
          end)

        "(#{placeholders})"
      end)

    sql = "INSERT INTO #{Target.quote_ident(spec.table)} (#{names})#{override} VALUES #{tuples}"
    {sql, Enum.concat(rows)}
  end

  defp mark_done(pg, table, last_rowid, copied, fingerprint) do
    record_progress(pg, table, last_rowid, copied, true, fingerprint)
  end

  defp record_progress(conn, table, last_rowid, copied, done, fingerprint) do
    Postgrex.query!(
      conn,
      """
      INSERT INTO #{Preflight.progress_table()} (table_name, last_rowid, rows_copied, done, source_fingerprint)
      VALUES ($1, $2, $3, $4, $5)
      ON CONFLICT (table_name) DO UPDATE
      SET last_rowid = EXCLUDED.last_rowid, rows_copied = EXCLUDED.rows_copied, done = EXCLUDED.done
      """,
      [table, last_rowid, copied, done, fingerprint]
    )
  end

  # ---- sequences ----------------------------------------------------------------

  defp reset_sequences(pg, tables) do
    for table <- tables, column <- table.columns, column.sequence != nil do
      case Target.query!(
             pg,
             "SELECT max(#{Target.quote_ident(column.name)}) FROM #{Target.quote_ident(table.name)}"
           ) do
        [[nil]] ->
          :ok

        [[max]] ->
          Target.query!(pg, "SELECT setval($1::text::regclass, $2)", [column.sequence, max])
      end
    end

    :ok
  end
end
