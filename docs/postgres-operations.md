# Operating Wardmast on Postgres

Operator guide for the Postgres storage flavour (`WARDMAST_DB_ADAPTER=postgres`
build), plus a short developer note on the two flavours. SQLite remains the
default; see `docs/database-migrations.md` for the migration layout and
`docs/sqlite-to-postgres-import.md` to move an existing install.

Every variable below is read by `Archeto.DbConfig`
(`apps/archeto/lib/archeto/db_config.ex`), the single place the environment
becomes `Archeto.Repo` options.

## Requirements

* Postgres **15 or newer** (CI runs `postgres:17`).
* A database and role created by you; Wardmast runs its migrations on boot.

## Configuration

Set **exactly one** source family. Setting more than one fails the boot and
names the variables.

| Family | Variables |
| --- | --- |
| URL | `DATABASE_URL`, or `DATABASE_URL_REF` (a secret pointer; it wins over `DATABASE_URL`) |
| Parts | `WARDMAST_DB_HOST` (required), `WARDMAST_DB_NAME` (required), `WARDMAST_DB_PORT` (default 5432), `WARDMAST_DB_USER`, `WARDMAST_DB_PASSWORD` or `WARDMAST_DB_PASSWORD_REF` (ref wins), `WARDMAST_DB_SSLMODE`, `WARDMAST_DB_SSL_CA_FILE` |
| SQLite | `DATABASE_PATH` (SQLite build only; refused on Postgres) |

* URL form: `postgres://user:pass@host:5432/dbname?sslmode=verify-full&sslrootcert=/path/ca.pem`
  (`postgres://` or `postgresql://`; user and password are URL-decoded).
* `*_REF` values are resolved through the external secret-reference
  mechanism (`Archeto.SecretRefs.External`); an unresolvable or empty ref
  fails the boot. Prefer a ref over a literal password in the unit's env file.
* `POOL_SIZE` sets the connection pool (default 10 on Postgres).
* `WARDMAST_DB_KEY` / `WARDMAST_DB_KEY_REF` are refused on Postgres: there is
  no SQLCipher. Encrypt at the Postgres or volume layer.
* `arb doctor` shows host, port, database, user and SSL mode, never the
  password or URI.

## TLS

The default mode is `disable`. Set the mode with `WARDMAST_DB_SSLMODE`, or
`sslmode=` in `DATABASE_URL`:

| Mode | Behaviour |
| --- | --- |
| `disable` | No TLS. |
| `require` | TLS, certificate **not** verified. |
| `verify-ca` | Certificate chain verified, hostname not checked. |
| `verify-full` | Chain and hostname verified. Use this on any untrusted network. |

For `verify-ca` / `verify-full`, the CA is `WARDMAST_DB_SSL_CA_FILE` (or
`sslrootcert=` in the URL); without one the OS trust store is used. Any other
mode value fails the boot.

## Pooling

Connect directly or through PgBouncer in **session** mode. PgBouncer
**transaction** mode is not yet supported: planned features that rely on
session state (a leader lease with advisory locks) need a stable session.
Size `POOL_SIZE` against the server's `max_connections`, leaving room for
migrations, `psql` and other clients.

## Backups

Backups are the operator's job. Wardmast's own file backups (the SQLite
copy used by `archeto server deploy`) do not cover Postgres. Use `pg_dump`
for logical backups, or base backups with WAL archiving (PITR) for point-in-time
recovery. Test a restore before you rely on it.

## Sizing

Start with a small instance (2 vCPU, 4 GB RAM) and a pool of 10. Disk grows
with run history; most volume lives in the object store rather than the
database (`docs/object-store.md`). Raise `POOL_SIZE` only if you see
connection-queue time.

## Developer note: two build flavours

* The flavour is chosen at build time (`WARDMAST_DB_ADAPTER=postgres` builds
  into `_build_postgres`); the default is SQLite.
* Migrations: never add to `priv/repo/migrations/` (frozen SQLite history) or
  `priv/repo/migrations_postgres/` (baseline). New migrations go in
  `priv/repo/migrations_common/`, portable Ecto DSL only.
* Tests: `@tag :sqlite_flavour` / `@tag :postgres_flavour` for single-flavour
  tests. See `docs/database-migrations.md`, "Testing on Postgres".
