defmodule Wardmast.Repo.Dialect do
  @moduledoc """
  The seam raw SQL goes through so one statement runs on both storage flavours
  (`Wardmast.Repo.adapter_flavour/0`; PG-4a bd-b7cvov reads, PG-4b bd-3twmnv
  writes). Prefer an `Ecto.Query`; where raw SQL has to stay, write it once,
  SQLite style (`?1` / `?` placeholders), and let this module carry it.

  ## Running a statement

    * `query!/2`, `query/2` — the driver's own result (a Postgres `timestamp` is
      a `NaiveDateTime`, a `uuid` 16 raw bytes);
    * `read!/2`, `rows!/2` — the same with each value made alike on both
      flavours (read paths): a Postgres `timestamp` comes back as the
      fixed-width `YYYY-MM-DDTHH:MM:SS.ffffffZ` text SQLite keeps, a `numeric`
      (`SUM` over a `bigint`) as an integer or float, never a `Decimal`.
      `rows!/2` returns each row as a map keyed by column name.

  On Postgres the placeholders become `$N` (numbered placeholders keep their
  number, so a value may be reused; bare `?` are numbered in order; a `?` inside
  a `'...'` literal is left alone). A `DateTime` parameter is bound in the form
  the column stores: the fixed-width text on SQLite (so text comparison is time
  comparison), a `NaiveDateTime` on Postgres. A statement must not hold a
  literal `?` outside a `'...'` literal (Postgres' jsonb operators among them).

  What a placeholder cannot carry the caller converts with the helpers here:

    * `uuid/1`: a `uuid` column takes a 16-byte binary on Postgres (strings only
      work on SQLite, which stores uuids as text). Read one back raw with
      `load_uuid/1`, or `CAST(col AS TEXT)`, which is the same on both;
    * `datetime/1`, `timestamp/1`: a timestamp in the form this flavour's column
      compares by.

  ## Spellings that differ

  Anything the SQL *text* itself must differ on is chosen with `pick/1`, a map
  keyed by flavour (do not compare `adapter_flavour()` to a literal: the build
  has exactly one value, so the type checker rejects the other arm). Ready-made:

    * `week_bucket/1` — the Monday that starts a timestamp's week, as text;
    * `insertion_order_sql/2`, `insertion_order/2` — a row's insertion order
      (SQLite's implicit row id; on Postgres a column that orders the same);
    * `like_operator/0` — `LIKE` is case-insensitive for ASCII on SQLite, so
      Postgres spells it `ILIKE`;
    * `array_nonempty_sql/1` — a JSON-array / `text[]` column holds an element;
    * `json_text/2` — a text value out of a JSON column, in an `Ecto.Query`.
  """

  alias Wardmast.Repo

  @type flavour :: :sqlite | :postgres

  @doc "The storage flavour this build was compiled for."
  @spec flavour() :: flavour()
  def flavour, do: Repo.adapter_flavour()

  # ---- running raw SQL ------------------------------------------------------

  @doc "Runs `sql` (SQLite style) with `params` through `Wardmast.Repo`; raises on error."
  @spec query!(String.t(), list()) :: Postgrex.Result.t() | Exqlite.Result.t()
  # `sql` is a statement the calling module wrote (or text it generated from literals and
  # `?N` placeholders); `translate/3` only renames placeholders. Every value is a bound param.
  # sobelow_skip ["SQL.Query"]
  def query!(sql, params \\ []) do
    {sql, params} = translate(sql, params, Repo.adapter_flavour())
    Repo.query!(sql, params)
  end

  @doc "Like `query!/2`, returning `{:ok, result}` or `{:error, exception}`."
  @spec query(String.t(), list()) ::
          {:ok, Postgrex.Result.t() | Exqlite.Result.t()} | {:error, Exception.t()}
  # As `query!/2`: caller-written SQL, values bound.
  # sobelow_skip ["SQL.Query"]
  def query(sql, params \\ []) do
    {sql, params} = translate(sql, params, Repo.adapter_flavour())
    Repo.query(sql, params)
  end

  @doc """
  `query!/2` with `rows` normalised (see the moduledoc), as
  `%{columns: [String.t()], rows: [list()]}`.
  """
  @spec read!(String.t(), list()) :: %{columns: [String.t()], rows: [list()]}
  def read!(sql, params \\ []) do
    flavour = Repo.adapter_flavour()
    result = query!(sql, params)
    %{columns: result.columns, rows: Enum.map(result.rows, &normalize_row(&1, flavour))}
  end

  @doc "`read!/2`, each row a map keyed by column name."
  @spec rows!(String.t(), list()) :: [%{optional(String.t()) => term()}]
  def rows!(sql, params \\ []) do
    %{columns: cols, rows: rows} = read!(sql, params)
    Enum.map(rows, fn row -> cols |> Enum.zip(row) |> Map.new() end)
  end

  @doc "`\"?1, ?2, ...\"` for `count` values, numbered after `offset`."
  @spec placeholders(non_neg_integer(), non_neg_integer()) :: String.t()
  def placeholders(count, offset \\ 0) when count > 0,
    do: Enum.map_join(1..count, ", ", &"?#{&1 + offset}")

  @doc """
  Refuses, by raising, to run `what` on a flavour other than `:sqlite`: the
  guard of code that only exists for the frozen SQLite migration history
  (`priv/repo/migrations`, which a Postgres database never replays — it starts
  from its own baseline), so a stray call on Postgres fails loudly instead of
  running SQLite-dialect SQL against it. `flavour` is the build's own; tests pass
  the other to see the refusal.
  """
  @spec ensure_sqlite!(String.t(), flavour()) :: :ok
  def ensure_sqlite!(what, flavour \\ Repo.adapter_flavour())
  def ensure_sqlite!(_what, :sqlite), do: :ok

  def ensure_sqlite!(what, flavour) do
    raise ArgumentError,
          "#{what} is SQLite-only (it backs a migration in the frozen SQLite history, " <>
            "which a #{flavour} database never replays); refusing to run it on #{flavour}"
  end

  @doc "The value `choices` holds for this build's flavour."
  @spec pick(%{required(flavour()) => value}) :: value when value: var
  def pick(%{} = choices), do: Map.fetch!(choices, Repo.adapter_flavour())

  @doc """
  The statement and parameters as `flavour` takes them. Public so both arms
  can be tested on either build.
  """
  @spec translate(String.t(), list(), flavour()) :: {String.t(), list()}
  def translate(sql, params, :sqlite), do: {sql, Enum.map(params, &sqlite_param/1)}

  def translate(sql, params, :postgres) do
    {renumber(sql, ""), Enum.map(params, &postgres_param/1)}
  end

  defp sqlite_param(%DateTime{} = at), do: stamp(at)
  defp sqlite_param(other), do: other

  defp postgres_param(%DateTime{} = at), do: DateTime.to_naive(at)
  defp postgres_param(other), do: other

  # The stored width: six fractional digits, `Z`.
  defp stamp(%DateTime{} = at),
    do: DateTime.to_iso8601(%{at | microsecond: {elem(at.microsecond, 0), 6}})

  @doc "A result value as SQLite returns it; Postgres' timestamps and decimals differ."
  @spec normalize_value(term(), flavour()) :: term()
  def normalize_value(%NaiveDateTime{} = at, :postgres),
    do: NaiveDateTime.to_iso8601(%{at | microsecond: {elem(at.microsecond, 0), 6}}) <> "Z"

  def normalize_value(%DateTime{} = at, :postgres), do: stamp(at)

  def normalize_value(%Decimal{} = n, :postgres) do
    if n.exp >= 0, do: Decimal.to_integer(n), else: Decimal.to_float(n)
  end

  def normalize_value(value, _flavour), do: value

  defp normalize_row(row, flavour), do: Enum.map(row, &normalize_value(&1, flavour))

  # ---- parameters ------------------------------------------------------------

  @doc """
  `id` as a parameter for a `uuid` column: the 16-byte binary Postgrex wants on
  Postgres, the string itself on SQLite. An already-dumped binary and `nil` pass
  through. On Postgres a string that is no uuid binds as `nil` — such an id
  cannot match a row.
  """
  @spec uuid(String.t() | binary() | nil) :: String.t() | binary() | nil
  def uuid(nil), do: nil

  def uuid(id) when is_binary(id) do
    dump = fn
      <<_::binary-size(16)>> = raw ->
        raw

      other ->
        case Ecto.UUID.dump(other) do
          {:ok, bin} -> bin
          :error -> nil
        end
    end

    Map.fetch!(%{postgres: dump, sqlite: & &1}, Repo.adapter_flavour()).(id)
  end

  @doc """
  A `uuid` column read through a raw query, as the string every other part of
  the codebase holds: Postgres returns the 16 raw bytes, SQLite the text.
  """
  @spec load_uuid(binary() | nil) :: String.t() | nil
  def load_uuid(nil), do: nil
  def load_uuid(<<_::binary-size(16)>> = raw), do: Ecto.UUID.load!(raw)
  def load_uuid(string) when is_binary(string), do: string

  @doc """
  The smallest `uuid`-column value, to start an `id > ?` page from: `""` sorts
  below every text id on SQLite, the nil uuid below every other uuid on Postgres.
  """
  @spec min_id() :: binary()
  def min_id, do: pick(%{sqlite: "", postgres: <<0::128>>})

  @doc """
  `at` as a parameter for a timestamp column: Ecto's own ISO 8601 text on SQLite
  (so it compares lexically with every other row), a `NaiveDateTime` on Postgres.
  """
  @spec datetime(DateTime.t()) :: String.t() | NaiveDateTime.t()
  def datetime(%DateTime{} = at) do
    Map.fetch!(
      %{sqlite: &DateTime.to_iso8601/1, postgres: &DateTime.to_naive/1},
      Repo.adapter_flavour()
    ).(at)
  end

  @doc """
  `at` for a schemaless `Repo.insert_all/3` row or a raw parameter, where Ecto
  has no schema to dump through: the `DateTime` itself on SQLite (its adapter
  stores it as ISO text), a `NaiveDateTime` on Postgres (`timestamp` columns).
  `nil` passes through.
  """
  @spec timestamp(DateTime.t() | nil) :: DateTime.t() | NaiveDateTime.t() | nil
  def timestamp(nil), do: nil

  def timestamp(%DateTime{} = at) do
    Map.fetch!(%{sqlite: & &1, postgres: &DateTime.to_naive/1}, Repo.adapter_flavour()).(at)
  end

  # ---- spellings ---------------------------------------------------------------

  @doc """
  SQL for the Monday that starts the week of the timestamp `column_sql`, as
  `YYYY-MM-DD` text (`Date.from_iso8601!/1` reads it on both flavours).
  `column_sql` is an expression of ours — a column or a `?N` placeholder.
  """
  @spec week_bucket(String.t()) :: String.t()
  def week_bucket(col) do
    pick(%{
      sqlite: "date(substr(#{col}, 1, 10), 'weekday 0', '-6 days')",
      postgres: "to_char(date_trunc('week', CAST(#{col} AS timestamp)), 'YYYY-MM-DD')"
    })
  end

  @doc """
  An `ORDER BY` term for a row's insertion order, for tables that have no
  timestamp finer than their rows: SQLite's implicit row id; on Postgres
  `pg_column`, which must order the same way (a `bigint` identity such as
  `ticket_transitions.seq`, or a UUIDv7 `id`). `table_alias` qualifies it.
  """
  @spec insertion_order_sql(String.t(), String.t()) :: String.t()
  def insertion_order_sql(table_alias, pg_column) do
    pick(%{sqlite: "#{table_alias}.rowid", postgres: "#{table_alias}.#{pg_column}"})
  end

  @doc """
  The case-insensitive pattern operator: `LIKE` on SQLite (case-insensitive for
  ASCII by default), `ILIKE` on Postgres, whose `LIKE` is case-sensitive.
  """
  @spec like_operator() :: String.t()
  def like_operator, do: pick(%{sqlite: "LIKE", postgres: "ILIKE"})

  @doc """
  SQL that is true for a JSON-array column holding at least one element, for a
  column that is JSON text on SQLite and `text[]` on Postgres.
  """
  @spec array_nonempty_sql(String.t()) :: String.t()
  def array_nonempty_sql(col) do
    pick(%{
      sqlite: "(#{col} IS NOT NULL AND #{col} NOT IN ('', '[]', 'null'))",
      postgres: "(#{col} IS NOT NULL AND cardinality(#{col}) > 0)"
    })
  end

  # ---- Ecto query macros -------------------------------------------------------

  @doc """
  In an `Ecto.Query`: the insertion-order term of binding `t` — `fragment("rowid")`
  on SQLite, the column `pg_column` of `t` (an atom) on Postgres.

      order_by: [t.ticket_id, t.at, Dialect.insertion_order(t, :seq)]
  """
  defmacro insertion_order(binding, pg_column) do
    Map.fetch!(
      %{
        sqlite: quote(do: fragment("rowid")),
        postgres: quote(do: field(unquote(binding), unquote(pg_column)))
      },
      Wardmast.Resource.Storage.flavour()
    )
  end

  @doc """
  In an `Ecto.Query`: the text at `path` (a literal list of keys) of the JSON
  column `field`, `nil` when there is none or the column does not hold valid
  JSON. SQLite: `json_extract`, guarded by `json_valid`; Postgres: `#>>`.

      Dialect.json_text(e.raw, ["arb_usage_source", "cost_source"])
  """
  defmacro json_text(field, path) when is_list(path) do
    sql_path = "$" <> Enum.map_join(path, &".#{&1}")
    pg_path = "{#{Enum.join(path, ",")}}"

    Map.fetch!(
      %{
        sqlite:
          quote do
            fragment(
              unquote("CASE WHEN json_valid(?) THEN json_extract(?, '#{sql_path}') END"),
              unquote(field),
              unquote(field)
            )
          end,
        postgres:
          quote do
            fragment(unquote("(? #>> '#{pg_path}')"), unquote(field))
          end
      },
      Wardmast.Resource.Storage.flavour()
    )
  end

  # ---- placeholder rewrite -----------------------------------------------------

  defp renumber(sql, acc), do: renumber(sql, acc, 0)

  # `'...'` literal: copy through to the closing quote (`''` is an escaped quote).
  defp renumber("'" <> rest, acc, n) do
    {literal, rest} = take_literal(rest, "'")
    renumber(rest, acc <> literal, n)
  end

  defp renumber("?" <> rest, acc, n) do
    case Integer.parse(rest) do
      {num, after_num} -> renumber(after_num, acc <> "$#{num}", n)
      :error -> renumber(rest, acc <> "$#{n + 1}", n + 1)
    end
  end

  defp renumber(<<c, rest::binary>>, acc, n), do: renumber(rest, acc <> <<c>>, n)
  defp renumber("", acc, _n), do: acc

  defp take_literal("''" <> rest, acc), do: take_literal(rest, acc <> "''")
  defp take_literal("'" <> rest, acc), do: {acc <> "'", rest}
  defp take_literal(<<c, rest::binary>>, acc), do: take_literal(rest, acc <> <<c>>)
  defp take_literal("", acc), do: {acc, ""}
end
