defmodule Wardmast.Release.DbImport.Verify do
  @moduledoc """
  Verification of a finished SQLite -> Postgres import (PG-8, bd-88j3e1). The
  import is only reported as successful if every check here passes.

    * `row_counts` — every table has as many rows in Postgres as in the file.
    * `checksums` — an order-independent checksum per table, computed from the
      SQLite file *as it is now* (re-read, not remembered from the copy) and from
      Postgres, over every column the copy wrote. A row's digest is SHA-256 of
      its canonical column texts (`Wardmast.Release.DbImport.Convert.canon_source/2`
      and `canon_target/2`, written independently); a table's checksum is the
      sum of the row digests modulo 2^128, so row order does not matter and a
      duplicated or missing row does.
    * `ticket_transitions` — the table holds exactly the rows the file had: the
      `issues` triggers did not add a second set.
    * `foreign_keys` — no row anywhere points at a missing parent (the copy ran
      with the foreign keys off, so this is where they are enforced).
    * `cloak_decrypt` — a sample of every Cloak-encrypted column decrypts with
      the configured `WARDMAST_CLOAK_KEY`. Reports only counts.
    * `boot_smoke` — the migrations are all up and `Wardmast.Repo` reads a row of
      every Ash resource through the resources' own types (uuid, jsonb, arrays,
      timestamps), the way the server will.

  Each check is `%{name: atom, status: :ok | :failed | :skipped, detail: term}`.
  """

  alias Wardmast.Release.DbImport.Convert
  alias Wardmast.Release.DbImport.Copy
  alias Wardmast.Release.DbImport.Preflight
  alias Wardmast.Release.DbImport.Source
  alias Wardmast.Release.DbImport.Target

  @type check :: %{name: atom(), status: :ok | :failed | :skipped, detail: term()}

  @modulus Bitwise.bsl(1, 128)
  @sample 3

  @doc "Run every check. `opts`: `:smoke` (a zero-arity function running the boot smoke), `:vault`."
  @spec run(String.t(), pid(), Preflight.plan(), keyword()) :: {[check()], map()}
  def run(source, pg, plan, opts \\ []) do
    {:ok, conn} = Source.open(source)

    try do
      {count_check, counts} = row_counts(conn, pg, plan)
      {checksum_check, sums} = checksums(conn, pg, plan)

      checks = [
        count_check,
        checksum_check,
        transitions_check(pg, plan, counts),
        foreign_key_check(pg, plan),
        cloak_check(pg, plan, opts),
        smoke_check(opts)
      ]

      {checks, %{counts: counts, checksums: sums}}
    after
      Source.close(conn)
    end
  end

  @doc "`true` when no check failed."
  @spec ok?([check()]) :: boolean()
  def ok?(checks), do: Enum.all?(checks, &(&1.status in [:ok, :skipped]))

  # ---- row counts ------------------------------------------------------------------

  defp row_counts(conn, pg, plan) do
    counts =
      Map.new(plan.tables, fn table ->
        source =
          if Map.has_key?(plan.source_tables, table.name),
            do: elem(Source.stats(conn, table.name), 0),
            else: 0

        [[target]] = Target.query!(pg, "SELECT count(*) FROM #{Target.quote_ident(table.name)}")
        {table.name, %{source: source, target: target}}
      end)

    differing =
      for {name, %{source: s, target: t}} <- counts,
          s != t,
          do: %{table: name, source: s, target: t}

    {check(:row_counts, differing == [], %{tables: map_size(counts), differing: differing}),
     counts}
  end

  # ---- checksums -------------------------------------------------------------------

  defp checksums(conn, pg, plan) do
    sums =
      Map.new(plan.tables, fn table ->
        spec = Copy.spec(table, Map.get(plan.source_tables, table.name, []), plan)

        source =
          if Map.has_key?(plan.source_tables, table.name),
            do: source_sum(conn, spec),
            else: {0, 0}

        {table.name, %{source: format(source), target: format(target_sum(pg, spec))}}
      end)

    differing =
      for {name, %{source: s, target: t}} <- sums,
          s != t,
          do: %{table: name, source: s, target: t}

    {check(:checksums, differing == [], %{tables: map_size(sums), differing: differing}), sums}
  end

  defp format({count, sum}),
    do:
      "#{count}:" <>
        (sum |> Integer.to_string(16) |> String.pad_leading(32, "0") |> String.downcase())

  @batch 2_000

  defp source_sum(conn, spec) do
    stream_source(conn, spec, -9_223_372_036_854_775_808, {0, 0})
  end

  defp stream_source(conn, spec, after_rowid, acc) do
    case Source.read_batch(conn, spec.table, spec.source_columns, after_rowid, @batch) do
      [] ->
        acc

      rows ->
        acc =
          Enum.reduce(rows, acc, fn [rowid | raw], acc ->
            add(acc, source_row_canon(spec, rowid, raw))
          end)

        stream_source(conn, spec, rows |> List.last() |> hd(), acc)
    end
  end

  defp source_row_canon(spec, rowid, raw) do
    Enum.map(spec.columns, fn column ->
      {column.name, source_canon(column, rowid, raw)}
    end)
  end

  defp source_canon(%{origin: :rowid}, rowid, _raw), do: Integer.to_string(rowid)

  defp source_canon(%{origin: {:source, index}} = column, _rowid, raw) do
    case Enum.at(raw, index) do
      nil ->
        case column do
          %{not_null: true, default: {:ok, default}} -> Convert.canon_target(default, column.type)
          _ -> nil
        end

      value ->
        case Convert.canon_source(value, column.type) do
          {:ok, text} -> text
          {:error, reason} -> "\u0000unreadable:#{inspect(reason)}"
        end
    end
  end

  defp target_sum(pg, spec) do
    names = Enum.map_join(spec.columns, ", ", &Target.quote_ident(&1.name))
    sql = "SELECT #{names} FROM #{Target.quote_ident(spec.table)}"

    {:ok, acc} =
      Postgrex.transaction(
        pg,
        fn conn ->
          conn
          |> Postgrex.stream(sql, [], max_rows: @batch)
          |> Enum.reduce({0, 0}, fn %{rows: rows}, acc ->
            Enum.reduce(rows, acc, fn row, acc -> add(acc, target_row_canon(spec, row)) end)
          end)
        end,
        timeout: :timer.minutes(30)
      )

    acc
  end

  defp target_row_canon(spec, row) do
    spec.columns
    |> Enum.zip(row)
    |> Enum.map(fn {column, value} -> {column.name, Convert.canon_target(value, column.type)} end)
  end

  defp add({count, sum}, named_texts) do
    digest = :crypto.hash(:sha256, Enum.map(named_texts, &frame/1))
    <<head::unsigned-128, _::binary>> = digest
    {count + 1, rem(sum + head, @modulus)}
  end

  defp frame({name, nil}), do: [<<byte_size(name)::32>>, name, 0]
  defp frame({name, text}), do: [<<byte_size(name)::32>>, name, 1, <<byte_size(text)::64>>, text]

  # ---- ticket_transitions -------------------------------------------------------------

  defp transitions_check(pg, plan, counts) do
    if Enum.any?(plan.tables, &(&1.name == "ticket_transitions")) do
      %{source: source, target: target} = Map.fetch!(counts, "ticket_transitions")
      [[distinct]] = Target.query!(pg, "SELECT count(DISTINCT id) FROM ticket_transitions")

      check(:ticket_transitions, source == target and distinct == target, %{
        source: source,
        target: target,
        distinct_ids: distinct
      })
    else
      %{name: :ticket_transitions, status: :skipped, detail: :no_table}
    end
  end

  # ---- foreign keys --------------------------------------------------------------------

  defp foreign_key_check(pg, plan) do
    orphans =
      Enum.flat_map(plan.fks, fn fk ->
        join =
          fk.columns
          |> Enum.zip(fk.ref_columns)
          |> Enum.map_join(" AND ", fn {c, p} ->
            "p.#{Target.quote_ident(p)} = c.#{Target.quote_ident(c)}"
          end)

        not_null = Enum.map_join(fk.columns, " AND ", &"c.#{Target.quote_ident(&1)} IS NOT NULL")

        [[count]] =
          Target.query!(
            pg,
            "SELECT count(*) FROM #{Target.quote_ident(fk.table)} c WHERE #{not_null} AND NOT EXISTS " <>
              "(SELECT 1 FROM #{Target.quote_ident(fk.ref_table)} p WHERE #{join})"
          )

        if count > 0, do: [%{foreign_key: fk.name, table: fk.table, orphans: count}], else: []
      end)

    check(:foreign_keys, orphans == [], %{checked: length(plan.fks), orphans: orphans})
  end

  # ---- Cloak -----------------------------------------------------------------------------

  defp cloak_check(pg, plan, opts) do
    columns = for t <- plan.tables, c <- t.columns, c.type == :bytea, do: {t.name, c.name}
    samples = Enum.flat_map(columns, &sample(pg, &1))

    if samples == [] do
      %{name: :cloak_decrypt, status: :skipped, detail: :no_encrypted_rows}
    else
      decrypt = Keyword.get(opts, :decrypt, &default_decrypt/1)
      failed = for {table, column, raw} <- samples, not decrypt.(raw), do: "#{table}.#{column}"

      detail = %{sampled: length(samples), failed: Enum.uniq(failed)}

      detail =
        if failed == [],
          do: detail,
          else:
            Map.put(
              detail,
              :hint,
              "is WARDMAST_CLOAK_KEY (or _REF) the key the SQLite install used?"
            )

      check(:cloak_decrypt, failed == [], detail)
    end
  end

  defp sample(pg, {table, column}) do
    sql =
      "SELECT #{Target.quote_ident(column)} FROM #{Target.quote_ident(table)} " <>
        "WHERE #{Target.quote_ident(column)} IS NOT NULL ORDER BY 1 LIMIT #{@sample}"

    pg |> Target.query!(sql) |> Enum.map(fn [raw] -> {table, column, raw} end)
  end

  # AshCloak stores base64 text of the Cloak envelope; the settings columns store
  # the envelope itself. Either is a decrypt that must succeed under the key.
  defp default_decrypt(raw) do
    ensure_vault()

    decodings =
      case Base.decode64(raw) do
        {:ok, decoded} -> [decoded, raw]
        :error -> [raw]
      end

    Enum.any?(decodings, fn candidate ->
      match?({:ok, _}, Wardmast.Vault.decrypt(candidate))
    end)
  rescue
    _ -> false
  end

  defp ensure_vault do
    if Process.whereis(Wardmast.Vault) == nil do
      _ = Wardmast.Vault.key!()
      {:ok, _} = Wardmast.Vault.start_link([])
    end

    :ok
  end

  # ---- boot smoke ---------------------------------------------------------------------------

  defp smoke_check(opts) do
    case Keyword.get(opts, :smoke) do
      nil ->
        %{name: :boot_smoke, status: :skipped, detail: :not_configured}

      fun ->
        case fun.() do
          :ok -> check(:boot_smoke, true, %{})
          {:error, detail} -> check(:boot_smoke, false, detail)
        end
    end
  end

  defp check(name, true, detail), do: %{name: name, status: :ok, detail: detail}
  defp check(name, false, detail), do: %{name: name, status: :failed, detail: detail}
end
