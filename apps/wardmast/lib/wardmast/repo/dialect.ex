defmodule Wardmast.Repo.Dialect do
  @moduledoc """
  The small seam between the SQL Wardmast writes by hand and the two storage
  flavours (`Wardmast.Resource.Storage`: SQLite by default, Postgres in a
  `WARDMAST_DB_ADAPTER=postgres` build). Prefer an `Ecto.Query`; where raw SQL
  has to stay, write it once, SQLite style, and let this module carry it.

  ## Raw SQL: `query!/2`, `rows!/2`

  A statement uses `?` or `?N` placeholders. On Postgres they become `$N`.
  Parameters and results are made alike on both flavours:

    * a `DateTime` parameter is bound in the form the column stores: the
      fixed-width `YYYY-MM-DDTHH:MM:SS.ffffffZ` text SQLite keeps (so text
      comparison is time comparison), a `NaiveDateTime` for Postgres'
      `timestamp`;
    * a Postgres `timestamp` comes back as that same text, and a `numeric`
      (`SUM` over a `bigint`) as an integer or float, never a `Decimal`;
    * a uuid is **not** converted implicitly — a text value cannot be told from
      a 16-byte uuid. Bind it with `uuid/1` and read it back with
      `CAST(col AS TEXT)`, which is the same statement on both flavours.

  The `?` is the only character the translation looks at: a statement must not
  hold a literal `?` (Postgres' jsonb operators among them).

  ## Spellings that differ

    * `week_bucket/1` — the Monday that starts a timestamp's week, as text;
    * `insertion_order_sql/2`, `insertion_order/2` — a row's insertion order
      (SQLite's implicit row id; on Postgres a column that orders the same);
    * `like_operator/0` — `LIKE` is case-insensitive for ASCII on SQLite, so
      Postgres spells it `ILIKE`;
    * `json_text/2` — a text value out of a JSON column, in an `Ecto.Query`.

  `adapter_flavour/0` is fixed when the build compiles, so the macros pick
  their arm at compile time: the other flavour's SQL never reaches the repo.
  """

  alias Wardmast.Repo

  @flavour Wardmast.Resource.Storage.flavour()

  @doc "The storage flavour this build was compiled for."
  @spec flavour() :: :sqlite | :postgres
  def flavour, do: @flavour

  # ---- running raw SQL ------------------------------------------------------

  @doc """
  Runs `sql` (SQLite style) through `Wardmast.Repo`. Returns the driver's
  result with `rows` normalised (see the moduledoc).
  """
  @spec query!(String.t(), list()) :: %{columns: [String.t()], rows: [list()]}
  # The statement is the caller's own text; every value travels in `params`.
  # sobelow_skip ["SQL.Query"]
  def query!(sql, params \\ []) do
    {sql, params} = translate(sql, params, @flavour)
    result = Repo.query!(sql, params)
    %{columns: result.columns, rows: Enum.map(result.rows, &normalize_row(&1, @flavour))}
  end

  @doc "`query!/2`, each row a map keyed by column name."
  @spec rows!(String.t(), list()) :: [%{optional(String.t()) => term()}]
  def rows!(sql, params \\ []) do
    %{columns: cols, rows: rows} = query!(sql, params)
    Enum.map(rows, fn row -> cols |> Enum.zip(row) |> Map.new() end)
  end

  @doc "`\"?1, ?2, ...\"` for `count` values, numbered after `offset`."
  @spec placeholders(non_neg_integer(), non_neg_integer()) :: String.t()
  def placeholders(count, offset \\ 0) when count > 0,
    do: Enum.map_join(1..count, ", ", &"?#{&1 + offset}")

  @doc """
  The statement and parameters as `flavour` takes them. Public so both arms
  can be tested on either build.
  """
  @spec translate(String.t(), list(), :sqlite | :postgres) :: {String.t(), list()}
  def translate(sql, params, :sqlite), do: {sql, Enum.map(params, &sqlite_param/1)}

  def translate(sql, params, :postgres) do
    {numbered, _max} =
      ~r/\?(\d*)/
      |> Regex.split(sql, include_captures: true)
      |> Enum.reduce({"", 0}, fn
        "?", {acc, max} -> {acc <> "$#{max + 1}", max + 1}
        "?" <> digits, {acc, max} -> {acc <> "$" <> digits, max(max, String.to_integer(digits))}
        text, {acc, max} -> {acc <> text, max}
      end)

    {numbered, Enum.map(params, &postgres_param/1)}
  end

  defp sqlite_param(%DateTime{} = at), do: stamp(at)
  defp sqlite_param(other), do: other

  defp postgres_param(%DateTime{} = at), do: DateTime.to_naive(at)
  defp postgres_param(other), do: other

  # The stored width: six fractional digits, `Z`.
  defp stamp(%DateTime{} = at),
    do: DateTime.to_iso8601(%{at | microsecond: {elem(at.microsecond, 0), 6}})

  @doc "A result value as SQLite returns it; Postgres' timestamps and decimals differ."
  @spec normalize_value(term(), :sqlite | :postgres) :: term()
  def normalize_value(%NaiveDateTime{} = at, :postgres),
    do: NaiveDateTime.to_iso8601(%{at | microsecond: {elem(at.microsecond, 0), 6}}) <> "Z"

  def normalize_value(%DateTime{} = at, :postgres), do: stamp(at)

  def normalize_value(%Decimal{} = n, :postgres) do
    if n.exp >= 0, do: Decimal.to_integer(n), else: Decimal.to_float(n)
  end

  def normalize_value(value, _flavour), do: value

  defp normalize_row(row, flavour), do: Enum.map(row, &normalize_value(&1, flavour))

  # The arm for this build's flavour. A map lookup rather than a clause per
  # flavour: `@flavour` is a compile-time constant, and the other arm is dead
  # code the type checker would warn about.
  defp pick(arms), do: Map.fetch!(arms, @flavour)

  # ---- parameters ------------------------------------------------------------

  @doc """
  A uuid as a raw-SQL parameter for a `uuid` column: the 16-byte binary Postgres
  wants, the string itself on SQLite (which stores uuids as text). `nil`, and on
  Postgres a string that is no uuid, bind as `nil` — such an id cannot match a
  row.
  """
  @spec uuid(String.t() | nil) :: String.t() | binary() | nil
  def uuid(nil), do: nil

  def uuid(id) when is_binary(id) do
    pick(%{
      sqlite: id,
      postgres:
        case Ecto.UUID.dump(id) do
          {:ok, bin} -> bin
          :error -> nil
        end
    })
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
end
