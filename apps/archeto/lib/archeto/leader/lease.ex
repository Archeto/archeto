defmodule Archeto.Leader.Lease do
  @moduledoc """
  The leader lease row (K8S-13, bd-2qfxlc; designs bd-1ox9yn §3.2, bd-d13eer §6).

  One row per lease `name` in `leader_leases`: who holds it (`holder`), a
  `fencing_token` that goes up by one every time the lease changes hands, and
  `expires_at_ms`. Every statement is one atomic upsert/update, so two
  contenders race on the row and exactly one wins. A row, not a session-level
  `pg_try_advisory_lock`, so it works through a pooler (PgBouncer in
  transaction mode) and survives a reconnect.

  Time is the **database's** clock, read inside the statement (`now_ms_sql/0`),
  never the caller's: pods whose clocks disagree still agree on who holds the
  lease. The statements are written once and run on both storage flavours
  through `Archeto.Repo.Dialect`; the server only uses them on Postgres
  (`Archeto.Leader`), the SQLite flavour keeps its pid file
  (`Archeto.SingleInstance`).

    * `acquire/3` — take a free or expired lease, or re-take our own. A change of
      holder bumps the fencing token; a re-take by the same holder keeps it.
    * `renew/4` — extend a lease we hold and that has not expired. An expired
      lease is **lost** even if nobody took it: the holder was out of touch for
      longer than the TTL and must start over (a fresh `acquire/3`).
    * `release/3` — expire our lease at once (graceful shutdown); the row stays,
      so the next holder's token is still higher.
    * `valid?/3` — the fence check for a writer that wants proof it still leads.

  `ensure_table!/0` creates the table idempotently. It is DDL outside the
  migration history on purpose: the lease must be taken **before** the boot
  migrator runs, so the table cannot depend on a migration.
  """

  alias Archeto.Repo
  alias Archeto.Repo.Dialect

  @type name :: String.t()
  @type holder :: String.t()
  @type token :: pos_integer()

  @create_sql """
  CREATE TABLE IF NOT EXISTS leader_leases (
    name TEXT PRIMARY KEY,
    holder TEXT NOT NULL,
    fencing_token BIGINT NOT NULL,
    expires_at_ms BIGINT NOT NULL
  )
  """

  @doc "Create the lease table if it does not exist; raises on a database error."
  @spec ensure_table!() :: :ok
  def ensure_table! do
    _ = Dialect.query!(@create_sql)
    :ok
  end

  @doc "`ensure_table!/0`, returning `{:error, exception}` instead of raising."
  @spec ensure_table() :: :ok | {:error, Exception.t()}
  def ensure_table do
    case Dialect.query(@create_sql) do
      {:ok, _} -> :ok
      {:error, e} -> {:error, e}
    end
  end

  @doc "The database's current time in epoch milliseconds, as a SQL expression."
  @spec now_ms_sql() :: String.t()
  def now_ms_sql do
    Dialect.pick(%{
      sqlite: "CAST(unixepoch('subsec') * 1000 AS INTEGER)",
      postgres: "CAST(extract(epoch FROM clock_timestamp()) * 1000 AS BIGINT)"
    })
  end

  @doc """
  Take the lease `name` for `holder` for `ttl_ms`: `{:ok, fencing_token}`, or
  `:held` when another holder's lease is still alive. `opts[:timeout]` bounds the
  database call.
  """
  @spec acquire(name(), holder(), pos_integer(), keyword()) :: {:ok, token()} | :held
  def acquire(name, holder, ttl_ms, opts \\ []) do
    now = now_ms_sql()

    sql = """
    INSERT INTO leader_leases (name, holder, fencing_token, expires_at_ms)
    VALUES (?1, ?2, 1, #{now} + ?3)
    ON CONFLICT (name) DO UPDATE SET
      holder = excluded.holder,
      fencing_token = CASE WHEN leader_leases.holder = excluded.holder
                           THEN leader_leases.fencing_token
                           ELSE leader_leases.fencing_token + 1 END,
      expires_at_ms = excluded.expires_at_ms
    WHERE leader_leases.holder = excluded.holder OR leader_leases.expires_at_ms <= #{now}
    RETURNING fencing_token
    """

    case run!(sql, [name, holder, ttl_ms], opts) do
      %{rows: [[token]]} -> {:ok, token}
      %{rows: []} -> :held
    end
  end

  @doc """
  Extend a lease `holder` holds at `token` to `ttl_ms` from now: `:ok`, or
  `:lost` when the row names another holder or token, or has expired.
  """
  @spec renew(name(), holder(), token(), pos_integer(), keyword()) :: :ok | :lost
  def renew(name, holder, token, ttl_ms, opts \\ []) do
    now = now_ms_sql()

    sql = """
    UPDATE leader_leases SET expires_at_ms = #{now} + ?4
    WHERE name = ?1 AND holder = ?2 AND fencing_token = ?3 AND expires_at_ms > #{now}
    RETURNING fencing_token
    """

    case run!(sql, [name, holder, token, ttl_ms], opts) do
      %{rows: [_]} -> :ok
      %{rows: []} -> :lost
    end
  end

  @doc "Expire the lease now, if `holder` still holds it at `token`. Always `:ok`."
  @spec release(name(), holder(), token(), keyword()) :: :ok
  def release(name, holder, token, opts \\ []) do
    sql = """
    UPDATE leader_leases SET expires_at_ms = 0
    WHERE name = ?1 AND holder = ?2 AND fencing_token = ?3
    """

    _ = run!(sql, [name, holder, token], opts)
    :ok
  end

  @doc """
  Whether `holder` holds an unexpired lease at `token`, on the database's clock.
  A writer that must not act for a deposed leader checks this first.
  """
  @spec valid?(name(), holder(), token(), keyword()) :: boolean()
  def valid?(name, holder, token, opts \\ []) do
    sql = """
    SELECT 1 FROM leader_leases
    WHERE name = ?1 AND holder = ?2 AND fencing_token = ?3 AND expires_at_ms > #{now_ms_sql()}
    """

    run!(sql, [name, holder, token], opts).rows != []
  end

  @doc "The lease row as `%{holder, token, expires_at_ms}`, or `nil`."
  @spec current(name()) :: %{holder: holder(), token: token(), expires_at_ms: integer()} | nil
  def current(name) do
    sql = "SELECT holder, fencing_token, expires_at_ms FROM leader_leases WHERE name = ?1"

    case run!(sql, [name], []).rows do
      [[holder, token, expires_at_ms]] ->
        %{holder: holder, token: token, expires_at_ms: expires_at_ms}

      [] ->
        nil
    end
  end

  @doc """
  Expire the lease `name` whoever holds it, as if its TTL had run out. For
  tests and an operator's break-glass (a pod known dead whose lease would
  otherwise be waited out). Always `:ok`.
  """
  @spec expire!(name()) :: :ok
  def expire!(name) do
    _ = run!("UPDATE leader_leases SET expires_at_ms = 0 WHERE name = ?1", [name], [])
    :ok
  end

  # The statements are written in this module (and the clock expression is a
  # fixed string); every value is a bound parameter.
  # sobelow_skip ["SQL.Query"]
  defp run!(sql, params, opts) do
    {sql, params} = Dialect.translate(sql, params, Repo.adapter_flavour())
    query_opts = Keyword.take(opts, [:timeout])
    Repo.query!(sql, params, query_opts)
  end
end
