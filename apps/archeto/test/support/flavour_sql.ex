defmodule Archeto.Test.FlavourSql do
  @moduledoc """
  Raw SQL for tests that run on both storage flavours (bd-6qgvtd).

  A test writes its statement once, SQLite style (`?` placeholders, `rowid`),
  and `query!/3` runs it on whichever flavour the build is: `?` becomes `$1,
  $2, ...` and `rowid` the `seq` identity column the Postgres baseline gives
  `ticket_transitions`, and a `DateTime` parameter becomes the `NaiveDateTime`
  Postgrex wants for a `timestamp` column.
  """

  alias Archeto.Repo
  alias Archeto.Repo.Dialect

  @doc "Runs `sql` with `params` through `Archeto.Repo`."
  @spec query!(String.t(), list()) :: Postgrex.Result.t() | Exqlite.Result.t()
  def query!(sql, params \\ []) do
    {sql, params} = translate(sql, params, Repo.adapter_flavour())
    Repo.query!(sql, params)
  end

  @doc """
  The statement and parameters as `flavour` takes them: `Archeto.Repo.Dialect`'s
  translation (`?` numbering, `DateTime` binding), plus `rowid` read as `seq`.
  """
  @spec translate(String.t(), list(), :sqlite | :postgres) :: {String.t(), list()}
  def translate(sql, params, :sqlite), do: Dialect.translate(sql, params, :sqlite)

  def translate(sql, params, :postgres) do
    # Placeholder rewriting (`?1` keeps its number, bare `?` count in order, `'...'`
    # literals are skipped) and DateTime params are the production seam's job.
    {numbered, params} = Dialect.translate(sql, params, :postgres)
    {String.replace(numbered, ~r/\browid\b/, "seq"), params}
  end

  @doc """
  `id` as a parameter for a `uuid` column: the 16-byte binary Postgrex wants on
  Postgres, the string itself on SQLite, which stores uuids as text.
  """
  @spec uuid(String.t()) :: String.t() | binary()
  def uuid(id) do
    Map.fetch!(%{postgres: &Ecto.UUID.dump!/1, sqlite: & &1}, Repo.adapter_flavour()).(id)
  end

  @doc """
  `value` as a parameter for a boolean column: `true`/`false` on Postgres, `1`/`0`
  on SQLite, which has no boolean type and whose driver binds a boolean as text.
  """
  @spec bool(boolean()) :: boolean() | 0 | 1
  def bool(value) when is_boolean(value) do
    Map.fetch!(%{postgres: value, sqlite: if(value, do: 1, else: 0)}, Repo.adapter_flavour())
  end

  @doc """
  `value` as a parameter for a JSON or array column (`jsonb`, `jsonb[]`, `text[]`
  on Postgres; JSON-encoded text on SQLite).
  """
  @spec json(term()) :: term()
  def json(value) do
    Map.fetch!(%{postgres: value, sqlite: Jason.encode!(value)}, Repo.adapter_flavour())
  end

  @doc """
  Whether a captured `usage_events` read selects the `raw` column itself, rather
  than only feeding it to the flavour's JSON accessors (`json_extract`/`json_valid`
  on SQLite, `->`/`->>`/`#>`/`#>>` on Postgres). The ledger's `raw` payload is the
  heavy column, so the read tests assert it is never selected as a value.
  """
  @spec selects_raw_column?(String.t()) :: boolean()
  def selects_raw_column?(sql) when is_binary(sql) do
    pattern =
      Map.fetch!(
        %{
          sqlite: ~r/(?<!json_valid\(|json_extract\()u0\."raw"/,
          postgres: ~r/u0\."raw"(?!\s*(?:->|#>))/
        },
        Repo.adapter_flavour()
      )

    Regex.match?(pattern, sql)
  end
end
