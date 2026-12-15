defmodule Wardmast.Repo.Dialect do
  @moduledoc """
  The seam raw-SQL writes go through so one statement runs on both storage
  flavours (`Wardmast.Repo.adapter_flavour/0`; PG-4b, bd-3twmnv).

  A statement is written once, SQLite style (`?1` / `?` placeholders), and
  `query!/2` runs it on whichever flavour the build is: on Postgres the
  placeholders become `$N` (numbered placeholders keep their number, so a value
  may be reused; bare `?` are numbered in order; a `?` inside a `'...'` literal
  is left alone) and a `DateTime` parameter becomes the `NaiveDateTime` Postgrex
  wants for a `timestamp` column.

  What a placeholder cannot carry the caller converts with the helpers here:

    * `uuid/1`: a `uuid` column takes a 16-byte binary on Postgres (strings only
      work on SQLite, which stores uuids as text);
    * `load_uuid/1`: the reverse, for a `uuid` column read back raw;
    * `datetime/1`: a timestamp in the form this flavour's column compares by.

  Anything the SQL *text* itself must differ on (JSON, array and length
  functions, `INSERT OR`, `CAST(... AS BLOB)`) is chosen with `pick/1`, a map
  keyed by flavour. Do not compare `adapter_flavour()` to a literal: the build
  has exactly one value, so the type checker rejects the other arm.
  """

  alias Wardmast.Repo

  @type flavour :: :sqlite | :postgres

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

  @doc "The statement and parameters as `flavour` takes them."
  @spec translate(String.t(), list(), flavour()) :: {String.t(), list()}
  def translate(sql, params, :sqlite), do: {sql, params}

  def translate(sql, params, :postgres) do
    {renumber(sql, ""), Enum.map(params, &postgres_param/1)}
  end

  @doc """
  `id` as a parameter for a `uuid` column: the 16-byte binary Postgrex wants on
  Postgres, the string itself on SQLite. An already-dumped binary and `nil` pass
  through.
  """
  @spec uuid(String.t() | binary() | nil) :: String.t() | binary() | nil
  def uuid(nil), do: nil

  def uuid(id) when is_binary(id) do
    dump = fn
      <<_::binary-size(36)>> = string -> Ecto.UUID.dump!(string)
      other -> other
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

  defp postgres_param(%DateTime{} = at), do: DateTime.to_naive(at)
  defp postgres_param(other), do: other
end
