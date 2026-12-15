# Database migrations: where they go

Wardmast ships two storage flavours (`Wardmast.Resource.Storage`): SQLite, the
default, and Postgres (`WARDMAST_DB_ADAPTER=postgres`, built into
`_build_postgres`). One migration history cannot serve both, so the migrations
live in three directories under `apps/wardmast/priv/repo/` (bd-6qgvtd):

| Directory | Runs on | What it holds |
| --- | --- | --- |
| `migrations/` | SQLite | The 201-migration history, **frozen** at version `20261211200000` (call it **H**). Nothing is added, edited or renamed. |
| `migrations_postgres/` | Postgres | One baseline at version H, plus nothing else. |
| `migrations_common/` | both | **Every new migration**, written in portable Ecto DSL. |

`Wardmast.Migrations.Paths` is the single definition. A SQLite database runs
`[migrations, migrations_common]`, a Postgres one
`[migrations_postgres, migrations_common]`. `Wardmast.Boot.Migrator`,
`Wardmast.Release.migrate/0`, `mix wardmast.migrate`, `Wardmast.Migrations.count_pending/0`
and the `ecto.migrate` / `ecto.rollback` / `ecto.migrations` Mix aliases
(`apps/wardmast/mix.exs`) all use it, so plain `mix ecto.migrate` is right on
either flavour. Because the Postgres baseline sits at the legacy head, both
flavours share every `schema_migrations` version from H on.

## Adding a migration

```sh
cd apps/wardmast
mix ecto.gen.migration add_widgets --migrations-path priv/repo/migrations_common
```

* The version must sort after H (the generator's current timestamp does). A
  test fails a `migrations_common/` file at or before H and any duplicate
  version across the directories.
* **Write it in Ecto's migration DSL only** (`create table`, `alter table`,
  `create index`, `create unique_index`, `create constraint`, `modify`, `add`,
  `remove`, `rename`, `references`). No `execute/1,2`, no `repo().query!`, no
  `fragment/1` defaults.
* If something genuinely has no DSL form (a trigger, a function, a partial
  expression index), branch on the adapter and give **both** adapters an arm:

  ```elixir
  case Wardmast.Repo.adapter_flavour() do
    :postgres -> execute("CREATE EXTENSION IF NOT EXISTS pg_trgm")
    :sqlite -> :ok
  end
  ```

  An `if`/`case`/`cond`/`with` whose condition names `adapter_flavour()` or
  `__adapter__()` is what the lint accepts as "this SQL is for that adapter".
* Do not run `mix ash_postgres.generate_migrations` for new work: it emits
  Postgres-only migrations and snapshots. A resource change is a hand-written
  portable migration, exactly as it was on SQLite.
* Do not add anything to `priv/repo/migrations/`: it is frozen, and a Postgres
  database never reads it. A migration added there would exist on one flavour
  only.

## The lint

`Wardmast.Migrations.Lint` reads each `migrations_common/*.exs` as a syntax tree
and reports `execute`, `query`/`query!`, `Ecto.Adapters.SQL.*` and `fragment`
calls outside an adapter branch. `test/wardmast/migrations/lint_test.exs` runs it
over the real directory (so `mix test` and CI fail on a violation) and over
fixtures in `test/fixtures/migration_lint/` that prove it fires.
`test/wardmast/migrations/paths_test.exs` enforces the freeze (no legacy file
past H) and the version rules.

## The Postgres baseline

`migrations_postgres/20261211200000_postgres_baseline.exs` was generated once
from the resources (`mix ash_postgres.generate_migrations` with
`WARDMAST_DB_ADAPTER=postgres`, against an empty snapshot) and then completed by
hand with what SQLite's history has and no Ash resource describes:

* the `ash-functions` SQL helpers (`uuid_generate_v7`, ...);
* the three plain-Ecto tables (`preview_leases`, `ticket_attachments`,
  `screenshot_captures`);
* indexes, the system-alerts and installation-settings uniqueness, the
  `issues.floor_priority` CHECK and the `review_coverage.derived_from` foreign
  key, found by diffing the migrated SQLite schema against the generated one;
* `ticket_transitions.seq`, an identity column standing in for SQLite's `rowid`
  (the `seq` attribute of `Wardmast.Tasks.TicketTransition` reads it);
* the two `ticket_transitions` triggers (`20261001052317` on SQLite) as PL/pgSQL
  functions plus `AFTER INSERT` / `AFTER UPDATE OF state` triggers, with the same
  transition naming and the same "never earlier than the previous row" rule. The
  clock is `clock_timestamp()`, not `now()`, so it is the statement's time as on
  SQLite and not the surrounding transaction's.

Left out on purpose: SQLite's `usage_events_cast_*_index` expression indexes
over `CAST(col AS TEXT)`, which exist because SQLite stores timestamps as text.

Known differences from the SQLite schema, all following the resources: four
columns that SQLite's `ALTER ... ADD COLUMN` left nullable are `NOT NULL` on
Postgres (`issues.verify_after_deploy`, `skills.managed_by`,
`worker_run_steps.source`; and `provider_accounts.endpoint_config` is nullable
there), so a SQLite-to-Postgres import must coalesce NULLs in them.

## Schema equivalence

`test/wardmast/migrations/schema_equivalence_test.exs` compares the migrated
database with the resources: the same columns per table (and per plain-Ecto
schema), no table without a resource, the named indexes exist and, on Postgres,
`NOT NULL` and the column type each attribute's storage type implies are read
from `information_schema`. It runs on whichever flavour the build is.

## Running the Postgres flavour locally

```sh
podman run -d --rm --name wardmast-pg -p 55433:5432 -e POSTGRES_PASSWORD=postgres postgres:16
cd apps/wardmast
export WARDMAST_DB_ADAPTER=postgres MIX_ENV=test \
       WARDMAST_TEST_DATABASE_URL=ecto://postgres:postgres@127.0.0.1:55433
mix test test/wardmast/migrations test/wardmast/tasks/ticket_transition_test.exs
```

The `test` alias creates the (per-partition) database and migrates it to head on
the Postgres paths first. `WARDMAST_DB_ADAPTER=postgres` selects `_build_postgres`,
so it never disturbs the SQLite build. CI runs the same files in the
`test-postgres` job. Tests tagged `:postgres_flavour` run only on this build,
`:sqlite_flavour` only on the default one; the rest of the suite is still
SQLite-only (raw SQLite SQL), which is what later Postgres tasks port.

## Release deploys

`arb server deploy` decides whether a rollback would strand a migration by
comparing the migration files packaged in two releases
(`WardmastCli.Cmd.ReleaseDeploy.ReleaseFiles`). It looks in `migrations/` and
`migrations_common/`, so a new common migration counts.
