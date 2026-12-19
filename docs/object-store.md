# Object store (`Archeto.ObjectStore`)

A small blob store behind one behaviour, so attachments, run logs and
home-clone bundles can outlive a node (K8S-8; the consumers are separate
tickets). Besides `arb doctor`'s probe it has two consumers, each on by default
only with the `S3` backend, so the `Local` default changes no existing
behaviour: run transcripts, prompts and the session-JSONL archive (K8S-10,
[below](#run-transcripts-prompts-and-the-session-archive-k8s-10)), and the
home-clone mirror (K8S-12, [home-clone-durability.md](home-clone-durability.md)).

| Backend | When | Where the bytes live |
| --- | --- | --- |
| `Local` (default) | single host, dev, test | files under `<data home>/objects` |
| `S3` | k8s, anything multi-node | any S3-compatible bucket: AWS S3, Cloudflare R2, Backblaze B2, MinIO |

The API is `put/get/head/delete/list/stream`; see the `Archeto.ObjectStore`
moduledoc for the error terms. Keys are relative, `/`-separated, with no empty,
`.` or `..` segments.

## Configuration

All settings are `ARCHETO_OBJECT_STORE_*` environment variables, read when used
(no restart-time caching beyond the secret cache of `*_REF`).

| Variable | Default | Meaning |
| --- | --- | --- |
| `ARCHETO_OBJECT_STORE` | `local` | `local` or `s3` |
| `ARCHETO_OBJECT_STORE_PREFIX` | none | prefix on every key, both backends (`install-1`) |
| `ARCHETO_OBJECT_STORE_PATH` | `<data home>/objects` | Local root |
| `ARCHETO_OBJECT_STORE_BUCKET` | required for `s3` | bucket name |
| `ARCHETO_OBJECT_STORE_ENDPOINT` | `https://s3.<region>.amazonaws.com` | `https://host[:port]`, no path |
| `ARCHETO_OBJECT_STORE_REGION` | `AWS_REGION`, `AWS_DEFAULT_REGION`, then `us-east-1` | SigV4 region (R2 uses `auto`) |
| `ARCHETO_OBJECT_STORE_PATH_STYLE` | `false` for AWS, `true` once an endpoint is set | `true`: `endpoint/bucket/key`; `false`: `bucket.endpoint/key` |
| `ARCHETO_OBJECT_STORE_ACCESS_KEY_ID`, `..._SECRET_ACCESS_KEY`, `..._SESSION_TOKEN` | ambient AWS chain | credentials |

Each credential also accepts a `_REF` pointer (`ARCHETO_OBJECT_STORE_SECRET_ACCESS_KEY_REF=file:/var/run/secrets/s3/secret`;
forms: `file:`, `aws-sm:`, `aws-ssm:`, `keychain:`, see `Archeto.SecretRefs.External`).
A `_REF` wins over the inline value and a broken one is an error, never a silent
fall-back. Leave the key pair unset to use the ambient AWS chain (environment,
container role, shared credentials file, instance role); setting only one half is an error.

Examples:

```sh
# MinIO / any self-hosted endpoint (path-style is the default with an endpoint)
ARCHETO_OBJECT_STORE=s3
ARCHETO_OBJECT_STORE_ENDPOINT=https://minio.storage.svc:9000
ARCHETO_OBJECT_STORE_BUCKET=archeto
ARCHETO_OBJECT_STORE_ACCESS_KEY_ID_REF=file:/var/run/secrets/objstore/access-key-id
ARCHETO_OBJECT_STORE_SECRET_ACCESS_KEY_REF=file:/var/run/secrets/objstore/secret-access-key

# Cloudflare R2
ARCHETO_OBJECT_STORE_ENDPOINT=https://<account>.r2.cloudflarestorage.com
ARCHETO_OBJECT_STORE_REGION=auto

# AWS with an IAM role: bucket (and optionally region) only
ARCHETO_OBJECT_STORE=s3
ARCHETO_OBJECT_STORE_BUCKET=archeto-prod
```

## Do not put the store on node-pinned storage

The reason for the store under Kubernetes is that data survives losing a node.
An S3 endpoint backed by a `local-path` (or any other node-local) volume, for
example a single-replica MinIO on `local-path`, pins the data to one node and
defeats that goal: when the node goes, so does the store. Use a managed bucket
(AWS S3, R2, B2) or an in-cluster store on replicated or network-attached
storage. The `Local` backend is for a single host and for dev/test; its root is
only as durable and as shared as the volume under it.

## Behaviour notes

- **Writes are single requests.** `put` of a stream needs `content_length:` and
  goes out as one `PUT` with an unsigned payload, so S3's 5 GiB single-object
  limit applies. Multipart upload is not implemented.
- **Reads stream by range.** `stream/2` issues `Range` GETs of `:chunk_size`
  (8 MiB) and never holds the object whole; an error mid-stream raises.
- **No retries.** Errors are returned for the caller to retry; S3 requests time
  out after 30 s without a response.
- **Local writes are atomic** (temp file, then rename) and a key through a
  symlink is refused.

## Run transcripts, prompts and the session archive (K8S-10)

`Archeto.Worker.RunLogStore` keeps a durable copy of what `output_log_root`
holds per run (`<run_id>.log`, `.prompt`, `.jsonl.gz`, `.db.gz`,
`.subagents/`). Once `OutputOffload` clears `worker_runs.output_lines` those
files are the only record, and a Kubernetes node's disk is disposable.

| Variable | Default | Meaning |
| --- | --- | --- |
| `ARCHETO_RUN_LOG_STORE` | `auto` | `auto`: on exactly when the object store is `s3`. `on`: also mirror into `Local` (dev aid, doubles the bytes). `off`: never |
| `ARCHETO_RUN_LOG_FLUSH_INTERVAL_SECONDS` | `60` | cadence of the live segment flush |
| `ARCHETO_RUN_LOG_RETENTION_DAYS` | unset (keep forever) | delete `runs/` objects older than this, from the `OutputOffload` sweep |

With the default `Local` backend nothing is written and every reader behaves as
before.

**Keys** (under `ARCHETO_OBJECT_STORE_PREFIX`, if any):

```
runs/<run_id>/segments/<12-digit byte offset>   live slices of the .log (deleted at run end)
runs/<run_id>/transcript.log.gz                 the whole transcript, at run end
runs/<run_id>/prompt.txt                        composed prompt (+ gate nudges)
runs/<run_id>/session.jsonl.gz                  session-JSONL archive (as SessionArchive wrote it)
runs/<run_id>/session.db.gz                     agy conversation db
runs/<run_id>/subagents/agent-*.gz              subagent transcripts
```

- **Live runs.** S3 objects are not appendable, so the local append-only `.log`
  is shipped in segments: every flush interval the complete lines written since
  the last flush go up as one object named by its start offset (a retry is
  idempotent; a trailing partial line waits). The prompt is re-synced when it
  changes. A crashed worker process gets a last flush; a crashed node or coordinator
  loses **at most the one unflushed segment** (about one interval of output).
- **Run end.** The whole transcript, prompt and session archive are uploaded,
  then the segments deleted. A failed upload is logged and retried the next time
  the run is written finished; the local files remain.
- **Reads.** `OutputLog.read_lines/1` (and `tail_lines`, `scan_for`),
  `PromptLog.read/1` and `SessionArchive.read/1`/`read_db/1` use the local file
  and fall back to the store when it is missing. A finished run's objects are
  cached back to `output_log_root`, so the dashboard's second read is local;
  a live run's segments are read but not cached. `OutputLog.open/1` rebuilds a
  lost local file from the flushed segments before appending resumes.
- **OutputOffload** clears `output_lines` / `output_summary` only when the object
  is confirmed in the store (a `HEAD`), not merely present locally.
- **Redaction.** Nothing new is written: transcript lines, prompts and the
  archive were redacted at the same points as before. The bucket is still
  **secret-bearing** (`docs/session-archive.md`): no public access, encrypt at
  rest (SSE-S3/SSE-KMS or the provider default), least-privilege credentials
  (`s3:PutObject`, `GetObject`, `DeleteObject`, `ListBucket` on the prefix).
- **Not covered:** review-record transcripts (`Archeto.Reviews.Transcript`) are
  written whole by their own module and are not uploaded yet; the pre-push step
  logs (`<run_id>.prepush/`) likewise.

### Uploading what is already on disk (K8S-17)

Runs that finished before the store was configured have their transcripts only on disk.
`bin/archeto eval 'Archeto.Release.migrate_run_logs()'` (`Archeto.Worker.RunLogStore.migrate/1`)
uploads every `<run_id>.log` under the output-log root, with its prompt and session archive,
whose transcript is not yet stored; it is idempotent and touches no database. Attachments
have the same one-shot, `Archeto.Release.migrate_attachments()`. Both are used by
[runbooks/migrate-to-kubernetes.md](runbooks/migrate-to-kubernetes.md), step 6.5.

### Retention / lifecycle

The default is to keep everything. Two ways to expire, use one:

1. **Server-side:** set `ARCHETO_RUN_LOG_RETENTION_DAYS=365`. The daily
   `OutputOffload` sweep deletes `runs/` objects last modified longer ago than
   that (`RunLogStore.expire/2`). It lists the prefix, so prefer (2) on very large buckets.
2. **Bucket lifecycle rule** (cheaper, no listing). AWS S3 / R2 / MinIO accept an
   `Expiration` rule on the prefix, optionally after a storage-class transition:

   ```json
   {
     "Rules": [{
       "ID": "expire-run-logs",
       "Status": "Enabled",
       "Filter": { "Prefix": "runs/" },
       "Transitions": [{ "Days": 90, "StorageClass": "STANDARD_IA" }],
       "Expiration": { "Days": 730 }
     }]
   }
   ```

   If `ARCHETO_OBJECT_STORE_PREFIX=install-1` is set, the rule prefix is
   `install-1/runs/`. Expiring an object while the database column is already
   cleared is permanent loss of that run's record — choose the window deliberately.

## `arb doctor`

The `object store` check (`GET /api/server/object_store`) puts a probe object,
`head`s it (the size must match) and deletes it, on whichever backend is
configured. It fails at the step that broke (`put failed on bucket b: HTTP 403
AccessDenied`, `cannot reach the endpoint (:econnrefused)`, ...) and never prints a
credential.

## Tests

`Archeto.ObjectStore.S3` is tested against `Archeto.Test.FakeS3`
(`apps/archeto/test/support/fake_s3.ex`), an in-process S3 fixture served
through Req's `plug:`; it **independently recomputes each request's SigV4
signature** and answers `403 SignatureDoesNotMatch` on a mismatch. It is a
signed-request fixture, not a real MinIO container; wire-level quirks of a
specific vendor are not covered.
