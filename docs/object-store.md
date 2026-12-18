# Object store (`Archeto.ObjectStore`)

A small blob store behind one behaviour, so attachments, run logs and
home-clone bundles can outlive a node (K8S-8; the consumers are separate
tickets). Besides `arb doctor`'s probe, its one consumer so far is the home-clone
mirror (K8S-12, [home-clone-durability.md](home-clone-durability.md)), which is on
by default only with the `S3` backend, so the `Local` default changes no existing
behaviour.

| Backend | When | Where the bytes live |
| --- | --- | --- |
| `Local` (default) | single host, dev, test | files under `<data home>/objects` |
| `S3` | k8s, anything multi-node | any S3-compatible bucket: AWS S3, Cloudflare R2, Backblaze B2, MinIO |

The API is `put/get/head/delete/list/stream`; see the `Archeto.ObjectStore`
moduledoc for the error terms. Keys are relative, `/`-separated, with no empty,
`.` or `..` segments.

## Configuration

All settings are `WARDMAST_OBJECT_STORE_*` environment variables, read when used
(no restart-time caching beyond the secret cache of `*_REF`).

| Variable | Default | Meaning |
| --- | --- | --- |
| `WARDMAST_OBJECT_STORE` | `local` | `local` or `s3` |
| `WARDMAST_OBJECT_STORE_PREFIX` | none | prefix on every key, both backends (`install-1`) |
| `WARDMAST_OBJECT_STORE_PATH` | `<data home>/objects` | Local root |
| `WARDMAST_OBJECT_STORE_BUCKET` | required for `s3` | bucket name |
| `WARDMAST_OBJECT_STORE_ENDPOINT` | `https://s3.<region>.amazonaws.com` | `https://host[:port]`, no path |
| `WARDMAST_OBJECT_STORE_REGION` | `AWS_REGION`, `AWS_DEFAULT_REGION`, then `us-east-1` | SigV4 region (R2 uses `auto`) |
| `WARDMAST_OBJECT_STORE_PATH_STYLE` | `false` for AWS, `true` once an endpoint is set | `true`: `endpoint/bucket/key`; `false`: `bucket.endpoint/key` |
| `WARDMAST_OBJECT_STORE_ACCESS_KEY_ID`, `..._SECRET_ACCESS_KEY`, `..._SESSION_TOKEN` | ambient AWS chain | credentials |

Each credential also accepts a `_REF` pointer (`WARDMAST_OBJECT_STORE_SECRET_ACCESS_KEY_REF=file:/var/run/secrets/s3/secret`;
forms: `file:`, `aws-sm:`, `aws-ssm:`, `keychain:`, see `Archeto.SecretRefs.External`).
A `_REF` wins over the inline value and a broken one is an error, never a silent
fall-back. Leave the key pair unset to use the ambient AWS chain (environment,
container role, shared credentials file, instance role); setting only one half is an error.

Examples:

```sh
# MinIO / any self-hosted endpoint (path-style is the default with an endpoint)
WARDMAST_OBJECT_STORE=s3
WARDMAST_OBJECT_STORE_ENDPOINT=https://minio.storage.svc:9000
WARDMAST_OBJECT_STORE_BUCKET=wardmast
WARDMAST_OBJECT_STORE_ACCESS_KEY_ID_REF=file:/var/run/secrets/objstore/access-key-id
WARDMAST_OBJECT_STORE_SECRET_ACCESS_KEY_REF=file:/var/run/secrets/objstore/secret-access-key

# Cloudflare R2
WARDMAST_OBJECT_STORE_ENDPOINT=https://<account>.r2.cloudflarestorage.com
WARDMAST_OBJECT_STORE_REGION=auto

# AWS with an IAM role: bucket (and optionally region) only
WARDMAST_OBJECT_STORE=s3
WARDMAST_OBJECT_STORE_BUCKET=wardmast-prod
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
