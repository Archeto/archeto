# Database migrations: where they go

Archeto ships two storage flavours (`Archeto.Resource.Storage`): SQLite, the
default, and Postgres (`WARDMAST_DB_ADAPTER=postgres`, built into
`_build_postgres`). One migration history cannot serve both, so the migrations
live in three directories under `apps/archeto/priv/repo/` (bd-6qgvtd):

| Directory | Runs on | What it holds |
| --- | --- | --- |
| `migrations/` | SQLite | The 201-migration history, **frozen** at version `20261211200000` (call it **H**). Nothing is added, edited or renamed. |
| `migrations_postgres/` | Postgres | One baseline at version H, plus nothing else. |
| `migrations_common/` | both | **Every new migration**, written in portable Ecto DSL. |

`Archeto.Migrations.Paths` is the single definition. A SQLite database runs
`[migrations, migrations_common]`, a Postgres one
`[migrations_postgres, migrations_common]`. `Archeto.Boot.Migrator`,
`Archeto.Release.migrate/0`, `mix archeto.migrate`, `Archeto.Migrations.count_pending/0`
and the `ecto.migrate` / `ecto.rollback` / `ecto.migrations` Mix aliases
(`apps/archeto/mix.exs`) all use it, so plain `mix ecto.migrate` is right on
either flavour. Because the Postgres baseline sits at the legacy head, both
flavours share every `schema_migrations` version from H on.

Moving an existing SQLite install onto Postgres is
`archeto server db import-sqlite` (runbook: `docs/sqlite-to-postgres-import.md`).

## Adding a migration

```sh
cd apps/archeto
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
  case Archeto.Repo.adapter_flavour() do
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

`Archeto.Migrations.Lint` reads each `migrations_common/*.exs` as a syntax tree
and reports `execute`, `query`/`query!`, `Ecto.Adapters.SQL.*` and `fragment`
calls outside an adapter branch. `test/archeto/migrations/lint_test.exs` runs it
over the real directory (so `mix test` and CI fail on a violation) and over
fixtures in `test/fixtures/migration_lint/` that prove it fires.
`test/archeto/migrations/paths_test.exs` enforces the freeze (no legacy file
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
  (the `seq` attribute of `Archeto.Tasks.TicketTransition` reads it);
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

`test/archeto/migrations/schema_equivalence_test.exs` compares the migrated
database with the resources: the same columns per table (and per plain-Ecto
schema), no table without a resource, the named indexes exist and, on Postgres,
`NOT NULL` and the column type each attribute's storage type implies are read
from `information_schema`. It runs on whichever flavour the build is.

## Raw SQL writes: `Archeto.Repo.Dialect`

A write that goes around Ash (a hand-written `UPDATE`/`INSERT`, a backfill) is
written once, SQLite style (`?1` / `?` placeholders), and run through
`Archeto.Repo.Dialect.query!/2`: on Postgres the placeholders become `$N` and a
`DateTime` parameter a `NaiveDateTime`. What a placeholder cannot carry is
converted by the caller:

| Need | Helper | SQLite | Postgres |
|---|---|---|---|
| a `uuid` column parameter | `Dialect.uuid/1` | the string | 16 bytes (a dumped binary and `nil` pass through) |
| a `uuid` column read back raw | `Dialect.load_uuid/1` | the string | the string form of the 16 bytes |
| a timestamp parameter | `Dialect.datetime/1` | Ecto's ISO 8601 text | `NaiveDateTime` |
| a timestamp in a schemaless `insert_all` row | `Dialect.timestamp/1` | the `DateTime` | `NaiveDateTime` |
| first page of an `id > ?` pager | `Dialect.min_id/0` | `""` | the nil uuid |
| SQL text that differs (`rowid`/`seq`, `instr`/`strpos`, `changes LIKE` on JSON text / `changes::text`, `CAST(.. AS BLOB)`/plain `bytea` compare) | `Dialect.pick(%{sqlite: .., postgres: ..})` | | |
| code that exists only for the frozen SQLite history | `Dialect.ensure_sqlite!/2` | runs | raises |

Ported this way (PG-4b, bd-3twmnv): the skills usage upsert, `SetRank`,
`Accounts.Merge`, the vault rotation compare-and-swap (`bytea` compared directly
on Postgres, no `CAST ... AS BLOB`), `OutputOffload`, the release manifest
diff in `UpdateCheck` (a Postgres database's baseline stands for every manifest
entry at or below it), the dolt importer's records, and every
`Archeto.Release.backfill/2` clause: `:ticket_transitions` (`seq` for `rowid`,
`jsonb` `changes`, a transaction-scoped advisory lock where SQLite takes
`BEGIN IMMEDIATE`), `:attention_spans`, `:usage_base_task`, `:utf8_text` (a
Postgres text column cannot hold invalid UTF-8, so it scans and finds nothing);
the others read and write through Ash. `PendingWriteTargetBackfill` and
`PendingWriteWorkspaceBackfill` only back migrations in the frozen SQLite
history and refuse to run on Postgres.

`Archeto.Test.FlavourSql` is the same translation for tests.

## Concurrent writers: `WriterLock` and `Repo.after_commit`

SQLite runs one writer at a time. Postgres runs writers side by side at READ
COMMITTED, and AshPostgres runs an action that has hooks inside a transaction.
Two rules follow (PG-5, bd-5isz7d):

- **A read-then-write section takes a writer lock.**
  `Archeto.Repo.WriterLock.transaction(scopes, fun)` runs `fun` in a transaction
  that holds one `pg_advisory_xact_lock` per scope on Postgres (sorted, so two
  sections that share scopes cannot deadlock) and is opened `IMMEDIATE` on
  SQLite. `WriterLock.lock!/1` takes the same locks from inside a transaction
  that is already open. The scopes in use:
  - `{"dependency_graph", workspace_id}`: the cycle check and every edge write.
  - `{"rank", workspace_id}`: rank moves and renumbering, through `Archeto.Tasks.Rank.transaction/2`.
  - `{"provider_settings", workspace_id}`.
  - `{"provider_account", account_id}` (`Accounts.writer_scope/1`): credential rotation, delete, merge and attach.
  - `{"issue_permissions", issue_id}`: permission grant and deny.
  - `"ticket_transition_backfill"`.

  A section that needs two scopes takes both in one call. `Create` and
  `BatchCreate` take rank before graph, and nothing nests them the other way
  round.
- **A hook whose effect leaves the database runs after the commit.** A PubSub
  broadcast, a process start or stop, a tracker sync, a cache invalidation or a
  mailbox delivery goes through `Archeto.Repo.after_commit/1`. The callback
  waits for the outermost transaction's commit and is dropped on rollback.
  Outside a transaction it runs at once, which covers SQLite, where actions run
  without one. A hook that only writes rows belonging to the same unit (an
  attention span, a permission record) stays inside the transaction.

`Archeto.Test.Unboxed.race/2` runs writers on separate connections that each
commit, released together from a barrier.
`test/archeto/tasks/multi_writer_test.exs` (`:postgres_flavour`, 15 rounds per
race) covers the races these locks close.
`test/archeto/tasks/lifecycle_broadcast_test.exs` (both flavours) checks that
each lifecycle broadcast fires once per transition.

## One server at a time: the leader lease (K8S-13)

`Archeto.SingleInstance` is a local ETS table plus a pid file: it stops a second
`mix phx.server` on one host, and means nothing across pods. Two server pods at
once (a replacement while the old one sits on a NotReady node) would each run
the boot reconcile sweep and orphan the other's live runs. So in the Postgres
flavour the guard is a **lease row** (`Archeto.Leader.Lease`, table
`leader_leases`: `name`, `holder`, `fencing_token`, `expires_at_ms`), not a
session-level `pg_try_advisory_lock`, so it also works through a pooler. The
SQLite flavour keeps the pid file, unchanged.

- `Archeto.Application.leader_gated/2` puts everything that follows the guard in
  the boot list (migrator, boot recovery, reconcile sweep, queues, patrols, every
  timer) under `Archeto.Leader.Supervisor`; the Repo, Vault, PubSub and
  `Archeto.Shutdown` stay always-on, so a standby answers its probes.
- `Archeto.Leader` takes the lease (atomic upsert; expiry judged by the
  **database's** clock), then starts those children, renews every `renew_ms`
  (default 10 s, TTL 30 s) and stops them when a renewal is refused or a
  renewal cannot reach the database for a TTL. The fencing token goes up by one
  on every change of holder (`Archeto.Leader.fencing_token/1`,
  `Archeto.Leader.Lease.valid?/4`). Tuning: `config :archeto, Archeto.Leader,
  ttl_ms:, renew_ms:, retry_ms:`.
- `GET /readyz` is 503 `{"reason":"not_leader"}` until the lease is held.
  `/healthz` never waits on it, so a standby is not restarted for waiting.
- A graceful stop frees the lease at once; a killed pod's lease is waited out
  (up to the TTL). `Lease.expire!/1` is the break-glass for a pod known dead.
- The lease table is created `IF NOT EXISTS` by the leader itself, not by a
  migration: the lease has to be held **before** the migrator runs.
- Run the server as a StatefulSet with `replicas: 1` (at-most-one) and let the
  lease be the fence behind it; this is the base for active/passive HA.

Not yet fenced: a children start already running when the lease is lost (a long
migration) finishes before it is stopped; per-write fencing by token is future
work.

## Testing on Postgres

The suite builds for either storage flavour (`WARDMAST_DB_ADAPTER`) and runs on
it. SQLite is the default; the Postgres flavour builds into `_build_postgres`, so
the two never disturb each other.

### Locally

Reuse the `postgres:17` of `compose.yml` (host port 5433, role `arbiter`, a
superuser, so it can create the per-partition databases):

```sh
docker compose up -d postgres        # or: podman compose up -d postgres
cd apps/archeto
export WARDMAST_DB_ADAPTER=postgres MIX_ENV=test \
       WARDMAST_TEST_DATABASE_URL=ecto://arbiter:arbiter_dev_password@127.0.0.1:5433
mix test test/archeto/migrations test/archeto/tasks/ticket_transition_test.exs
```

Any server works; a throwaway one is
`podman run -d --rm -p 127.0.0.1:55433:5432 -e POSTGRES_PASSWORD=postgres postgres:17`
with `ecto://postgres:postgres@127.0.0.1:55433`. The URL's path is ignored: each
`MIX_TEST_PARTITION` (or, unset, each worktree) gets its own database,
`archeto_test_<partition>`, so concurrent runs never share one. The `test`
alias creates it and migrates it to head on the Postgres paths first. The pool
is a normal one (10 connections) behind Ecto's SQL sandbox, so `async: true`
tests really run in parallel; SQLite keeps `pool_size: 1`.

### Tagging a test that is about one flavour

| Tag | Excluded on | Use for |
|---|---|---|
| `@tag :sqlite_flavour` / `@moduletag :sqlite_flavour` | Postgres | `PRAGMA`, the SQLite database file, `VACUUM INTO`, SQLCipher, `Repo` boot, replaying the SQLite migration history, `sqlite_master` |
| `@tag :postgres_flavour` / `@moduletag :postgres_flavour` | SQLite | anything that needs Postgres itself (advisory locks, `FOR UPDATE`, PL/pgSQL) |

The wardmast and archeto_web `test_helper.exs` exclude the other flavour's tag.
Give every tag a one-line reason and the ticket that owns the port where there
is one. A test that is meaningful on both flavours but whose SQL text differs is
not tagged: it picks the statement per `Repo.adapter_flavour()` (a map keyed by
flavour, as in `ticket_transition_test.exs`), or runs its raw SQL through
`Archeto.Test.FlavourSql` (`?` placeholders, `rowid`, uuid and datetime
parameters, `selects_raw_column?/1`). Do not compare `adapter_flavour()` to a
literal: the type checker knows the one value the build returns.

A test that only uses SQLite as a *file format* is not tagged: the agent session
archive reads and `VACUUM INTO`s the agent's own database through `Exqlite`,
which both flavours keep.

### CI

`ci.yml`'s `test-postgres` job is the same shard matrix as `test-shard`, built
with the Postgres flavour against a `services: postgres:17` container: **wardmast
x3 and archeto_web x2** (`archeto_cli` has no database).

| Trigger | Runs |
|---|---|
| `pull_request` | only if it changes `apps/archeto/lib/**`, `apps/archeto/priv/repo/**`, `config/**` or `mix.lock` (the `pg-changes` job decides; otherwise `test-postgres` is skipped) |
| `push` to `main` | always |
| `schedule` | nightly 03:17 UTC; the trigger is workflow-wide, so every job of `ci.yml` runs |

**A failing shard does not fail the check yet.** The merger reads every check
run's conclusion and treats a non-success as a failed pipeline, and the lists
below are not empty. A shard writes its result and failing tests to the job
summary, uploads the full log (`pg-test-log-<app>-<partition>`) and exits 0.
Once every failure is fixed or tagged, set the repository variable
`PG_TESTS_BLOCKING=true` and a failing shard fails its job.

### What still fails on Postgres

Measured on 2026-12-15 against `postgres:17` on the PG-3 baseline: `mix test`
per app, unsharded, on a loaded host (wardmast 29 min, archeto_web 7.5 min).

| App | Passed | Failed | Excluded |
|---|---|---|---|
| `apps/archeto` | 20761 / 21624 | 863 | 205 |
| `apps/archeto_web` | 3164 / 3580 | 416 | 41 |

Every failure is grouped by cause below and linked to the ticket that owns the
fix. None is hidden by a tag: a tag would make the failure invisible on the
flavour that needs it fixed, so `:sqlite_flavour` is used only where the test is
about SQLite itself (the tagged files are the ones the groups do not list). The
last group is the only one without a Postgres error of its own; most of it is a
knock-on of the groups above (for example a LiveView whose async read hits
`json_valid` and then fails on a missing element), so re-triage it once PG-4a and
PG-4b land. That re-triage is done; its results are under "Re-measured on
2026-12-17" below the lists.

| Cause | Tests | Files | Owner |
|---|---|---|---|
| Raw SQL in SQLite dialect (`?` placeholders, string ids bound to uuid columns, `instr`, array/length functions, `INSERT OR`...) | 971 | 116 | PG-4b bd-3twmnv |
| SQLite JSON functions (`json_valid`, `json_extract`, ...) in the usage/ledger reads | 156 | 31 | PG-4a bd-b7cvov: ported through `Archeto.Repo.Dialect` (`json_text/2` and the raw-SQL helpers); re-measure on the next `test-postgres` run |
| Runtime/boot config still reading a SQLite `DATABASE_PATH` or `Repo.config()[:database]` | 9 | 2 | PG-2 bd-de2cmd |
| Code that opens or hides the SQLite database file (`Jail.Hide.database_files/1`, `Doctor.Platform` database path) | 51 | 9 | PG-7 bd-c9uk4e; all pass since PG-5 bd-5isz7d (2026-12-17) |
| Assertion/runtime failures without a Postgres error of their own (knock-on of the rows above, sandbox-owner teardown noise, async timing) | 90 | 37 | re-triaged by PG-5 bd-5isz7d after PG-4a/4b: all pass (2026-12-17) |
| Fails on SQLite too in this environment (not Postgres) | 2 | 2 | baseline |

<details><summary>Raw SQL in SQLite dialect (971 tests, 116 files; PG-4b bd-3twmnv)</summary>

- `apps/archeto/test/archeto/nodes/session_test.exs` (74)
- `apps/archeto/test/archeto/nodes/session_cluster_test.exs` (42)
- `apps/archeto/test/archeto/loop/replay_test.exs` (38)
- `apps/archeto/test/archeto/loop/subject_stats_test.exs` (30)
- `apps/archeto/test/archeto/loop/trust_test.exs` (28)
- `apps/archeto/test/archeto/nodes/overview_test.exs` (28)
- `apps/archeto_web/test/archeto_web/node_channel_test.exs` (28)
- `apps/archeto_web/test/archeto_web/controllers/api/node_controller_test.exs` (26)
- `apps/archeto/test/archeto/nodes_test.exs` (23)
- `apps/archeto/test/archeto/nodes/recovery_test.exs` (22)
- `apps/archeto_web/test/archeto_web/live/nodes_live_test.exs` (22)
- `apps/archeto/test/archeto/nodes/session_credential_grant_test.exs` (21)
- `apps/archeto/test/archeto/nodes/cluster_upgrade_test.exs` (20)
- `apps/archeto/test/archeto/nodes/pairing_test.exs` (17)
- `apps/archeto_web/test/archeto_web/node_checkout_test.exs` (17)
- `apps/archeto/test/archeto/loop/corpus_test.exs` (16)
- `apps/archeto/test/archeto/tasks/ticket_transition_backfill_test.exs` (15)
- `apps/archeto_web/test/archeto_web/node_credential_test.exs` (15)
- `apps/archeto_web/test/archeto_web/remote_restart_test.exs` (15)
- `apps/archeto/test/archeto/nodes/update_test.exs` (14)
- `apps/archeto_web/test/archeto_web/controllers/api/loop_controller_test.exs` (14)
- `apps/archeto/test/archeto/loop/trust_promotion_test.exs` (13)
- `apps/archeto/test/archeto/quota/seats_test.exs` (13)
- `apps/archeto/test/archeto/reports/review_health_test.exs` (13)
- `apps/archeto_web/test/archeto_web/node_tier_guard_test.exs` (13)
- `apps/archeto_web/test/archeto_web/remote_run_test.exs` (13)
- `apps/archeto/test/archeto/loop/replay/subject_test.exs` (11)
- `apps/archeto/test/archeto/workers/output_offload_test.exs` (11)
- `apps/archeto_web/test/archeto_web/live/reports_live_test.exs` (11)
- `apps/archeto_web/test/archeto_web/node_bridge_test.exs` (11)
- `apps/archeto_web/test/archeto_web/node_join_test.exs` (11)
- `apps/archeto_web/test/archeto_web/node_bridge_e2e_test.exs` (10)
- `apps/archeto_web/test/archeto_web/node_join_script_run_test.exs` (10)
- `apps/archeto_web/test/archeto_web/plugs/node_auth_test.exs` (10)
- `apps/archeto/test/archeto/loop/corpus_scarcity_test.exs` (9)
- `apps/archeto/test/archeto/nodes/operator_test.exs` (9)
- `apps/archeto_web/test/archeto_web/remote_git_credential_test.exs` (9)
- `apps/archeto/test/archeto/loop/canary_cycle_test.exs` (8)
- `apps/archeto/test/archeto/loop/operator_canary_test.exs` (8)
- `apps/archeto/test/archeto/worker/placement_timeout_test.exs` (8)
- `apps/archeto/test/archeto/boot/config_migrator_test.exs` (7)
- `apps/archeto/test/archeto/loop/pending_write_target_backfill_test.exs` (7)
- `apps/archeto/test/archeto/reports/flow_test.exs` (7)
- `apps/archeto/test/archeto/skills/invocation_parser_test.exs` (7)
- `apps/archeto/test/archeto/worker/repo_cap_test.exs` (7)
- `apps/archeto_web/test/archeto_web/node_cluster_join_test.exs` (7)
- `apps/archeto_web/test/archeto_web/remote_credential_sync_test.exs` (7)
- `apps/archeto/test/archeto/boot/reconcile_sweep_test.exs` (6)
- `apps/archeto/test/archeto/loop/canary_matrix_test.exs` (6)
- `apps/archeto/test/archeto/loop/corpus_ci_test.exs` (6)
- `apps/archeto/test/archeto/loop/detector_backfill_test.exs` (6)
- `apps/archeto/test/archeto/loop/discovery_test.exs` (6)
- `apps/archeto/test/archeto/skills_test.exs` (6)
- `apps/archeto/test/archeto/usage/provider_account_backfill_test.exs` (6)
- `apps/archeto/test/archeto/usage/workspace_backfill_test.exs` (6)
- `apps/archeto/test/archeto/worker/dispatch_resume_placement_test.exs` (6)
- `apps/archeto_web/test/archeto_web/node_pairing_test.exs` (6)
- `apps/archeto_web/test/archeto_web/remote_research_read_test.exs` (6)
- `apps/archeto/test/archeto/attachments_test.exs` (5)
- `apps/archeto/test/archeto/tasks/attention_spans_test.exs` (5)
- `apps/archeto/test/archeto/vault/rotation_test.exs` (5)
- `apps/archeto/test/archeto/worker/dispatch_adopt_test.exs` (5)
- `apps/archeto_web/test/archeto_web/controllers/api/node_pairing_test.exs` (5)
- `apps/archeto/test/archeto/boot/ticket_transitions_test.exs` (4)
- `apps/archeto/test/archeto/loop/analysis_competence_feed_test.exs` (4)
- `apps/archeto/test/archeto/loop/analysis_difficulty_feed_test.exs` (4)
- `apps/archeto/test/archeto/mcp/loop_analysis_tools_test.exs` (4)
- `apps/archeto/test/archeto/release_test.exs` (4)
- `apps/archeto/test/archeto/usage/base_task_backfill_test.exs` (4)
- `apps/archeto/test/archeto/loop/canary_metrics_floor_test.exs` (3)
- `apps/archeto/test/archeto/loop/pass_integration_test.exs` (3)
- `apps/archeto/test/archeto/loop/pending_write_workspace_backfill_test.exs` (3)
- `apps/archeto/test/archeto/loop/proposals_test.exs` (3)
- `apps/archeto/test/archeto/quota_test.exs` (3)
- `apps/archeto/test/archeto/worker/executor/node_test.exs` (3)
- `apps/archeto/test/archeto/worker/prepush_check_gate_test.exs` (3)
- `apps/archeto_web/test/archeto_web/remote_checkout_test.exs` (3)
- `apps/archeto_web/test/archeto_web/remote_pull_test.exs` (3)
- `apps/archeto/test/archeto/loop/canary_ticker_test.exs` (2)
- `apps/archeto/test/archeto/loop/scarcity_pass_integration_test.exs` (2)
- `apps/archeto/test/archeto/reports/attention_waits_test.exs` (2)
- `apps/archeto/test/archeto/tasks/issue_lifecycle_test.exs` (2)
- `apps/archeto/test/archeto/tasks/issue_utf8_test.exs` (2)
- `apps/archeto/test/archeto/utf8_text_tables_test.exs` (2)
- `apps/archeto/test/archeto/worker/container_spawn_node_kind_test.exs` (2)
- `apps/archeto/test/archeto/worker/dispatch_test.exs` (2)
- `apps/archeto_web/test/archeto_web/controllers/api/message_utf8_test.exs` (2)
- `apps/archeto_web/test/archeto_web/controllers/api/worker_resume_held_by_node_test.exs` (2)
- `apps/archeto_web/test/archeto_web/live/nodes_live_pairing_test.exs` (2)
- `apps/archeto_web/test/archeto_web/live/run_detail_live_test.exs` (2)
- `apps/archeto_web/test/archeto_web/live/task_detail_attachments_test.exs` (2)
- `apps/archeto_web/test/archeto_web/remote_pass_test.exs` (2)
- `apps/archeto_web/test/archeto_web/remote_resume_test.exs` (2)
- `apps/archeto_web/test/archeto_web/remote_task_test.exs` (2)
- `apps/archeto/test/integration/budget_watch_tmux_test.exs` (1)
- `apps/archeto/test/archeto/accounts_test.exs` (1)
- `apps/archeto/test/archeto/attachments/retention_test.exs` (1)
- `apps/archeto/test/archeto/board/autopilot_integration_test.exs` (1)
- `apps/archeto/test/archeto/board/snapshot_load_test.exs` (1)
- `apps/archeto/test/archeto/doctor/spawn_canary_test.exs` (1)
- `apps/archeto/test/archeto/loop/replay/prompt_test.exs` (1)
- `apps/archeto/test/archeto/preview_test.exs` (1)
- `apps/archeto/test/archeto/quota/cloud_probe_test.exs` (1)
- `apps/archeto/test/archeto/reports/burn_up_test.exs` (1)
- `apps/archeto/test/archeto/reports/cost_test.exs` (1)
- `apps/archeto/test/archeto/reports/epic_waits_test.exs` (1)
- `apps/archeto/test/archeto/tasks/dolt_import/records_test.exs` (1)
- `apps/archeto/test/archeto/tasks/issue_engagement_test.exs` (1)
- `apps/archeto/test/archeto/tasks/issue_set_rank_test.exs` (1)
- `apps/archeto/test/archeto/tasks/rank_test.exs` (1)
- `apps/archeto/test/archeto/worker/container_spawn_remote_codex_test.exs` (1)
- `apps/archeto/test/archeto/workers/prepush_steps_test.exs` (1)
- `apps/archeto_web/test/archeto_web/controllers/api/account_controller_test.exs` (1)
- `apps/archeto_web/test/archeto_web/live/review_index_live_test.exs` (1)
- `apps/archeto_web/test/archeto_web/live_hooks_chrome_queries_test.exs` (1)
- `apps/archeto_web/test/archeto_web/remote_review_test.exs` (1)

</details>

<details><summary>SQLite JSON functions (156 tests, 31 files; PG-4a bd-b7cvov)</summary>

- `apps/archeto_web/test/archeto_web/live/providers_live_test.exs` (25)
- `apps/archeto/test/archeto/usage_test.exs` (19)
- `apps/archeto_web/test/archeto_web/controllers/api/usage_controller_test.exs` (14)
- `apps/archeto_web/test/archeto_web/live/providers_edit_test.exs` (12)
- `apps/archeto/test/archeto/accounts/overview_test.exs` (10)
- `apps/archeto_web/test/archeto_web/live/usage_live_test.exs` (10)
- `apps/archeto/test/archeto/usage/summarize_projection_test.exs` (8)
- `apps/archeto_web/test/archeto_web/live/providers_login_test.exs` (8)
- `apps/archeto/test/archeto/mcp/tools_test.exs` (6)
- `apps/archeto/test/archeto/usage/provider_account_rollup_test.exs` (6)
- `apps/archeto/test/archeto/quota/account_wide_hold_test.exs` (5)
- `apps/archeto/test/archeto/workers/step_stats_test.exs` (5)
- `apps/archeto/test/archeto/usage/source_test.exs` (4)
- `apps/archeto_web/test/archeto_web/live/session_index_live_test.exs` (3)
- `apps/archeto/test/archeto/sessions/usage_ingest_test.exs` (2)
- `apps/archeto/test/archeto/worker/usage_ledger_terminate_test.exs` (2)
- `apps/archeto_web/test/archeto_web/controllers/api/workspace_resolution_test.exs` (2)
- `apps/archeto_web/test/archeto_web/live/session_dock_live_test.exs` (2)
- `apps/archeto/test/archeto/agents/preflight_usage_test.exs` (1)
- `apps/archeto/test/archeto/mcp/read_gaps_test.exs` (1)
- `apps/archeto/test/archeto/quota/spend_cache_test.exs` (1)
- `apps/archeto/test/archeto/sessions/session_final_usage_ingest_test.exs` (1)
- `apps/archeto/test/archeto/workers/step_backfill_test.exs` (1)
- `apps/archeto_web/test/archeto_web/controllers/api/dependency_controller_test.exs` (1)
- `apps/archeto_web/test/archeto_web/controllers/api/issue_controller_test.exs` (1)
- `apps/archeto_web/test/archeto_web/live/nodes_live_pairing_test.exs` (1)
- `apps/archeto_web/test/archeto_web/node_bridge_test.exs` (1)
- `apps/archeto_web/test/archeto_web/remote_pass_test.exs` (1)
- `apps/archeto_web/test/archeto_web/remote_restart_test.exs` (1)
- `apps/archeto_web/test/archeto_web/remote_review_test.exs` (1)
- `apps/archeto_web/test/archeto_web/research_tier_test.exs` (1)

</details>

<details><summary>Runtime/boot config still reading a SQLite `DATABASE_PATH` or `Repo.config()[:database]` (9 tests, 2 files; PG-2 bd-de2cmd)</summary>

- `apps/archeto_web/test/archeto_web/endpoint_config_test.exs` (6)
- `apps/archeto/test/archeto/node_agent/runtime_config_test.exs` (3)

</details>

<details><summary>Code that opens or hides the SQLite database file (51 tests, 9 files; PG-7 bd-c9uk4e)</summary>

- `apps/archeto/test/archeto/agents/gemini_test.exs` (17)
- `apps/archeto/test/archeto/agents/qwen/jail_test.exs` (16)
- `apps/archeto/test/archeto/agents/grok_test.exs` (10)
- `apps/archeto/test/archeto/agents/grok/jail_test.exs` (2)
- `apps/archeto/test/archeto/agents/qwen/jail_bwrap_test.exs` (2)
- `apps/archeto/test/archeto/agents/gemini/jail_bwrap_test.exs` (1)
- `apps/archeto/test/archeto/doctor/platform_test.exs` (1)
- `apps/archeto/test/archeto/worker/jail_git_key_test.exs` (1)
- `apps/archeto/test/archeto/worker/jail_test.exs` (1)

</details>

<details><summary>Assertion/runtime failures without a Postgres error of their own (90 tests, 37 files; re-triage after PG-4a/4b; remainder PG-5 bd-5isz7d)</summary>

- `apps/archeto/test/archeto/accounts_test.exs` (12)
- `apps/archeto_web/test/archeto_web/remote_cluster_test.exs` (12)
- `apps/archeto/test/archeto/tasks/dependencies_test.exs` (6)
- `apps/archeto/test/archeto/tasks/dolt_import/records_test.exs` (6)
- `apps/archeto/test/archeto/mcp/tools_test.exs` (4)
- `apps/archeto_web/test/archeto_web/node_join_script_run_test.exs` (4)
- `apps/archeto/test/archeto/quota/account_wide_hold_test.exs` (3)
- `apps/archeto/test/archeto/tasks/bulk_edges_test.exs` (3)
- `apps/archeto_web/test/archeto_web/controllers/api/account_controller_test.exs` (3)
- `apps/archeto/test/archeto/tasks/batch_create_test.exs` (2)
- `apps/archeto/test/archeto/tasks/bulk_read_test.exs` (2)
- `apps/archeto/test/archeto/worker/completion_merge_test.exs` (2)
- `apps/archeto/test/archeto/worker/worker_env_test.exs` (2)
- `apps/archeto/test/archeto/workers/output_offload_test.exs` (2)
- `apps/archeto_web/test/archeto_web/controllers/api/dependency_controller_test.exs` (2)
- `apps/archeto_web/test/archeto_web/controllers/api/issue_batch_create_test.exs` (2)
- `apps/archeto_web/test/archeto_web/live/review_index_live_test.exs` (2)
- `apps/archeto_web/test/archeto_web/live/task_index_live_test.exs` (2)
- `apps/archeto/test/archeto/accounts/overview_test.exs` (1)
- `apps/archeto/test/archeto/loop/canary_cycle_test.exs` (1)
- `apps/archeto/test/archeto/quota/overage_test.exs` (1)
- `apps/archeto/test/archeto/reports/cost_test.exs` (1)
- `apps/archeto/test/archeto/skills/invocation_parser_test.exs` (1)
- `apps/archeto/test/archeto/tasks/dependency_test.exs` (1)
- `apps/archeto/test/archeto/tasks/ticket_transition_backfill_test.exs` (1)
- `apps/archeto/test/archeto/vault/rotation_test.exs` (1)
- `apps/archeto/test/archeto/worker/dispatch_test.exs` (1)
- `apps/archeto/test/archeto/worker/jail_hide_test.exs` (1)
- `apps/archeto/test/archeto/worker/usage_ledger_terminate_test.exs` (1)
- `apps/archeto/test/archeto/workflows/dispatch_queue_test.exs` (1)
- `apps/archeto_web/test/archeto_web/controllers/api/issue_controller_test.exs` (1)
- `apps/archeto_web/test/archeto_web/live/providers_live_test.exs` (1)
- `apps/archeto_web/test/archeto_web/live/reports_live_test.exs` (1)
- `apps/archeto_web/test/archeto_web/live/task_detail_live_test.exs` (1)
- `apps/archeto_web/test/archeto_web/live/task_detail_relationships_test.exs` (1)
- `apps/archeto_web/test/archeto_web/live/usage_live_test.exs` (1)
- `apps/archeto_web/test/archeto_web/live_hooks_chrome_queries_test.exs` (1)

</details>

<details><summary>Fails on SQLite too in this environment (2 tests, 2 files; baseline)</summary>

- `apps/archeto/test/archeto/test_support/qwen_cli_test.exs` (1)
- `apps/archeto/test/archeto/worker/withholding_test.exs` (1)

</details>

#### Re-measured on 2026-12-17 (PG-5, bd-5isz7d)

These results come from re-running files, not the whole suite. They were taken
against `postgres:17` after PG-4a, PG-4b and PG-7 merged, and every touched
file was also run on SQLite.

- **The last group (37 files):** all pass, the 23 archeto files and the 14
  archeto_web files. Nothing in that group is still owed.
- **The PG-7 group (9 files):** all 278 tests pass. A control run with the
  `Jail.Hide` fix reverted fails the same 51.
- **The raw-SQL group, in part:** these pass now:
  - the 10 `apps/archeto/test/archeto/nodes*` files (270 tests; a control run
    with the uuid binding reverted fails exactly these 270);
  - the 27 node and remote archeto_web files (`node_*`, `remote_*`,
    `controllers/api/node_*`, `plugs/node_auth_test.exs`);
  - `live/reports_live_test.exs`, `controllers/api/account_controller_test.exs`
    and `skills/invocation_parser_test.exs`.

  The rest of the raw-SQL group and the JSON group were not re-measured here.
  The next `test-postgres` run, whose job summary lists the failing tests, is
  the measure for those.

What was still broken after PG-4a/4b:

| Cause | Where | Fix |
|---|---|---|
| A uuid id bound as text (`uuid = character varying`), so no node could redeem a join token or have its pairing approved | `Archeto.Nodes` claim/unclaim, `Nodes.Pairing` transition/revert | `type(^id, Ecto.UUID)` |
| The Repo's `:database` (a database name on Postgres) taken for the SQLite file: `Hide.paths/1` raised, and every `hide_reads: true` jail with it | `Worker.Jail.Hide` | read it only on SQLite |
| A `uuid` column read back as 16 raw bytes and used as a map key | `Workers.PrepushSteps.coverage/1` (`/api/nodes`' `prepush_checks`) | `Dialect.load_uuid/1` |
| An unqualified counter in `ON CONFLICT DO UPDATE`, ambiguous on Postgres | the `skills_usage` upsert | `skills_usage.<col> + 1` |
| SQLite SQL, uuid binding or `render_async`'s 100 ms default in the tests themselves | the tests | `Repo.Dialect` / `FlavourSql`, an expectation picked per flavour, the scaled `@async_timeout` |

## Release deploys

`arb server deploy` decides whether a rollback would strand a migration by
comparing the migration files packaged in two releases
(`ArchetoCli.Cmd.ReleaseDeploy.ReleaseFiles`). It looks in `migrations/` and
`migrations_common/`, so a new common migration counts.
