# Moving a SQLite install to Postgres

`archeto server db import-sqlite` copies a host install's SQLite database into a
Postgres database, verifies the copy, and tells you whether to cut over
(PG-8, bd-88j3e1; design bd-d13eer section 5). It is the only supported way to
move an existing install into a cluster. The tool is
`Archeto.Release.DbImport`; it runs inside the **Postgres** release
(`bin/archeto eval`), because the `archeto` escript carries neither database driver.

> **Cutover is one way.** Writes made on Postgres after the cutover are **not**
> carried back to SQLite. Rolling back means pointing the server at the old
> SQLite file again, and everything written on Postgres since the cutover is lost.
> There is no Postgres-to-SQLite tool.

## What you need

* The Postgres release (the server image's, or a tarball built with
  `WARDMAST_DB_ADAPTER=postgres`) at **the same version** as the SQLite release
  that wrote the file. The import refuses a file that is not at exactly this
  release's SQLite migration head, so start the SQLite release once on the new
  version (it migrates on boot) and stop it again before importing.
* An empty Postgres database and a role that can `SET session_replication_role`
  (a superuser, or on Postgres 15+ `GRANT SET ON PARAMETER session_replication_role`).
  A dry run also needs `CREATEDB`.
* `WARDMAST_CLOAK_KEY` (or `_REF`) set to the **same value the SQLite install used**.
  Encrypted columns are copied byte for byte; the same key decrypts them.
* A **plaintext** SQLite file. A SQLCipher-encrypted one is refused: decrypt it
  first with the SQLite release (`bin/archeto eval "Archeto.Release.DbEncrypt.main(:decrypt)"`
  with `WARDMAST_DB_KEY` set; see `docs/database-encryption.md`) and import the
  decrypted copy it leaves.
* Disk for the snapshot: the import takes an `Archeto.Release.Backup` copy of the
  SQLite file first (`<data home>/snapshots/wardmast-pre-pgimport-<utc>.sqlite3`).

## Cutover

1. **Configure Postgres.** Set `DATABASE_URL` (or `DATABASE_URL_REF`, or the
   `WARDMAST_DB_*` parts) in the service's `wardmast.env`. Remove `DATABASE_PATH`:
   exactly one database source may be set. The SQLite path goes to the import as
   `--from`, never as `DATABASE_PATH`.
2. **Migrate the empty database** with the Postgres release:

   ```sh
   bin/archeto eval Archeto.Release.migrate
   ```

   Do not start the server against it: a boot writes rows, and the import wants
   an empty database.
3. **Rehearse.** Does everything below into a throw-away database on the same
   server (created, migrated, imported, verified, dropped), writing nothing real.
   It can be run while the SQLite server is still up only if you point `--from`
   at a copy (`sqlite3 arbiter.sqlite3 "VACUUM INTO '/tmp/copy.sqlite3'"`); on the
   live file it refuses, as a real run would.

   ```sh
   archeto server db import-sqlite --from ~/.arbiter/arbiter.sqlite3 --dry-run
   ```

   A dry run prints every verification result and the time it took; use it to
   size the downtime window. Fix whatever it refuses before the real run.
4. **Stop the SQLite server.** `systemctl --user stop wardmast` (or the dev
   server). The import refuses while any process has the file open.
5. **Import.**

   ```sh
   archeto server db import-sqlite --from ~/.arbiter/arbiter.sqlite3
   ```

   Progress goes to stderr, one line per table. Exit status 0 means every
   verification passed (see below).
6. **Start the server on Postgres** (`systemctl --user start wardmast`) and check
   `archeto server doctor`. The `ticket_transitions` triggers are live again; the
   first write after the cutover adds exactly one transition.
7. **Keep the SQLite file and the snapshot** until you are sure. They are your
   rollback.

## What the import checks

**Before writing anything** (fail closed; all failing checks are listed together):

| Refusal | Meaning |
| --- | --- |
| `flavour` | this is the SQLite build; run the Postgres release |
| `source_missing`, `source_empty` | no usable file at `--from` |
| `sqlcipher` | the file is encrypted; decrypt it first |
| `server_running` | another process has the file open |
| `integrity` | `PRAGMA integrity_check` is not clean |
| `schema_not_at_head` | the file's migrations are not exactly this release's SQLite history |
| `target_unreachable`, `target_not_migrated`, `target_ahead` | the Postgres side is not connectable, or not at exactly this release's head |
| `target_not_empty` | a table already has rows (the import never merges) |
| `replication_role` | the role cannot disable the `ticket_transitions` triggers |
| `schema_mismatch` | a table or column in SQLite that Postgres lacks, or a type the importer cannot convert |
| `null_violation` | a NULL in a column that is `NOT NULL` in Postgres with no constant default |
| `orphans` | a row whose foreign key points at nothing (SQLite may never have enforced it) |

A NULL in the three columns SQLite's `ALTER ... ADD COLUMN` left nullable
(`issues.verify_after_deploy`, `skills.managed_by`, `worker_run_steps.source`) takes
the Postgres column's default; the report lists how many rows were defaulted.

**The copy.** Tables are copied in foreign-key order, in batches (1000 rows) paged
by SQLite `rowid`. Each batch is one transaction that also records progress, so
an interrupted import stops at a batch boundary. Inside each transaction
`session_replication_role = replica`, which keeps the two `issues` triggers from
writing `ticket_transitions` rows; that table is copied as data instead. Types
are converted by the Postgres column's type: text uuid to `uuid`, ISO text to
`timestamp`, 0/1 to `boolean`, JSON text to `jsonb` and arrays. Serial and
identity sequences (`ticket_transitions.seq`, `events.seq`) are moved past the
largest copied value.

**Verification** (the import succeeds only if all pass; the SQLite file is re-read,
not remembered from the copy):

* `row_counts` equal in every table;
* `checksums`: an order-independent per-table checksum over every copied column,
  computed independently on both sides (a mismatch names the table);
* `ticket_transitions` holds exactly the file's rows and no duplicates;
* `foreign_keys`: no orphan anywhere (the copy ran with them off);
* `cloak_decrypt`: a sample of every Cloak-encrypted column decrypts with
  `WARDMAST_CLOAK_KEY`;
* `boot_smoke`: all migrations are up and `Archeto.Repo` reads a row of every Ash
  resource through its own types, the way the server will.

A timestamp column that Postgres holds at second precision (`timestamp(0)`) must
not have fractional seconds in SQLite: Postgres would round them, the checksum
would differ, and the import would report the table instead of silently changing it.

## If it stops or fails

* **Interrupted or a conversion error** (the report names the table, column and
  rowid; never the value): fix the cause and run again with `--resume`. It continues
  from the last committed batch of each table; the file must not have changed
  (`source_changed` otherwise). Without `--resume` the leftovers are refused rather
  than appended to.
* **Start over:** `--reset` truncates the partial import and its progress table
  (only ever when a partial import exists) and runs again. After a failed
  *verification* the safest reset is to drop and recreate the database, then migrate it.
* The SQLite file's contents are never modified: the import reads it through read-only
  connections (the one lock probe that checks no server holds it opens it read-write
  and writes nothing, though SQLite may checkpoint a WAL a crashed server left behind).

## Rollback

Until you have started the server on Postgres and accepted writes, rollback is
free: set `DATABASE_PATH` again (and remove `DATABASE_URL`), start the SQLite
release. Nothing on the SQLite side was touched.

After the server has run on Postgres, rolling back **loses every write made
on Postgres since the cutover**: tickets, runs, comments and settings. Nothing
carries them back. If you need to keep any, export them before pointing the
server back at `DATABASE_PATH`. If the SQLite file was damaged, restore it from the
snapshot the import took (`<data home>/snapshots/wardmast-pre-pgimport-*.sqlite3`).
