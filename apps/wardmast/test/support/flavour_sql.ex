defmodule Wardmast.Test.FlavourSql do
  @moduledoc """
  Raw SQL for tests that run on both storage flavours (bd-6qgvtd).

  A test writes its statement once, SQLite style (`?` placeholders, `rowid`),
  and `query!/3` runs it on whichever flavour the build is: `?` becomes `$1,
  $2, ...` and `rowid` the `seq` identity column the Postgres baseline gives
  `ticket_transitions`, and a `DateTime` parameter becomes the `NaiveDateTime`
  Postgrex wants for a `timestamp` column.
  """

  alias Wardmast.Repo

  @doc "Runs `sql` with `params` through `Wardmast.Repo`."
  @spec query!(String.t(), list()) :: Postgrex.Result.t() | Exqlite.Result.t()
  def query!(sql, params \\ []) do
    {sql, params} = translate(sql, params, Repo.adapter_flavour())
    Repo.query!(sql, params)
  end

  @doc "The statement and parameters as `flavour` takes them."
  @spec translate(String.t(), list(), :sqlite | :postgres) :: {String.t(), list()}
  def translate(sql, params, :sqlite), do: {sql, params}

  def translate(sql, params, :postgres) do
    {numbered, _} =
      sql
      |> String.split("?")
      |> Enum.reduce({"", 0}, fn
        part, {"", 0} -> {part, 1}
        part, {acc, n} -> {acc <> "$#{n}" <> part, n + 1}
      end)

    {String.replace(numbered, ~r/\browid\b/, "seq"), Enum.map(params, &param/1)}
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

  defp param(%DateTime{} = at), do: DateTime.to_naive(at)
  defp param(other), do: other
end
