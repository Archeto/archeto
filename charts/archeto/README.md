# archeto (server chart)

Runs the Archeto server (the primary) as one pod: `ghcr.io/archeto/archeto-server`
([docs/server-image.md](../../docs/server-image.md)). Its workers run on a cluster through
the separate [`archeto-node`](../archeto-node/README.md) chart; this chart never runs a
worker on the server pod.

```
oci://ghcr.io/archeto/charts/archeto        this chart: the server
oci://ghcr.io/archeto/charts/archeto-node   the cluster node controller (workers)
```

The chart and the image share one version: `helm package --version X --app-version X`
stamps the release, and the image tag defaults to the chart's `appVersion`.

## What it deploys

| Object | When |
| --- | --- |
| `Deployment` (1 replica, probes, pod mode, drain) | always |
| `Service` | `service.enabled` (default on) |
| `ServiceAccount` | `serviceAccount.create` (default on) |
| `PriorityClass` `archeto-server` | `priorityClass.create` (default on; cluster-scoped) |
| `Ingress` | `ingress.enabled` |
| `PersistentVolumeClaim` | only for `database.type=sqlite`, or `storage.data.persistence.enabled` |
| tailscale `ConfigMap`, empty state `Secret`, `Role`, `RoleBinding` | `tailscale.enabled` |

The chart renders **no Secret that holds data**. Every credential is referenced.

## Quick start (Postgres + an S3 bucket)

Create the Secrets first. Nothing below is in a values file, `helm get values` or the release record.

```sh
kubectl create namespace archeto

# SECRET_KEY_BASE and the cloak key (the key encrypts every stored secret: back it up,
# losing it makes them unreadable; docs/cloak-key-rotation.md).
kubectl -n archeto create secret generic archeto-secrets \
  --from-literal=secret-key-base="$(openssl rand -hex 32)" \
  --from-literal=cloak-key="$(openssl rand -base64 32)"

# The database URI (it carries the password)...
read -rs U && printf %s "$U" | kubectl -n archeto create secret generic archeto-db --from-file=uri=/dev/stdin
# ...or, for postgres by parts, only the password:
#   read -rs P && printf %s "$P" | kubectl -n archeto create secret generic archeto-db --from-file=password=/dev/stdin

# The object-store key pair.
kubectl -n archeto create secret generic archeto-objects \
  --from-literal=access-key-id=... --from-literal=secret-access-key=...
```

```sh
helm install archeto oci://ghcr.io/archeto/charts/archeto --version <release> -n archeto -f - <<'EOF'
installId:
  value: <openssl rand -hex 16>      # keep it; a replacement pod must reuse it
secrets:
  secretKeyBase: {existingSecret: archeto-secrets}
  cloakKey:      {existingSecret: archeto-secrets}
database:
  postgres:
    uri: {existingSecret: archeto-db}
objectStore:
  endpoint: https://<account>.r2.cloudflarestorage.com
  bucket: archeto
  region: auto
  credentials: {existingSecret: archeto-objects}
EOF
```

Ready-made value sets for each variant are in [`ci/`](ci/): `postgres-uri`,
`postgres-parts`, `sqlite`, `tailscale`, `ingress`. CI lints and kubeconform-validates every
one (`scripts/helm-chart-check.sh`).

## Database

`database.type` is `postgres` (default) or `sqlite`.

* **Postgres, by URI**: `database.postgres.uri` is a Secret key (`existingSecret`, `key`) or a
  `ref` that becomes `DATABASE_URL_REF`.
* **Postgres, by parts**: setting `database.postgres.host` selects it; `port`, `user`, `name`
  and `sslmode` are plain values (`WARDMAST_DB_HOST`, `_PORT`, `_USER`, `_NAME`, `_SSLMODE`). The
  password is `database.postgres.passwordSecret` (a Secret key, or a `ref` that becomes
  `WARDMAST_DB_PASSWORD_REF`). `sslCa` mounts a CA Secret for `WARDMAST_DB_SSL_CA_FILE`.
* URI and parts together, or neither, is a render error: `Archeto.DbConfig` accepts exactly one source.
* **SQLite**: `DATABASE_PATH` on a `ReadWriteOnce` claim, strategy `Recreate`. The published
  `archeto-server` image is the Postgres flavour (docs/server-image.md) and refuses a SQLite
  path, so SQLite needs a SQLite-flavour image in `image.repository`/`image.tag`. The file is on one
  node's disk: this is a lab or single-node setup, not a portable one.

Migrations run at boot inside the leader (`Archeto.Leader`), so there is no init container or Job.

## Portable storage

The source of truth is **Postgres plus the object store**, never a volume. (Design: K8S-1 and
the Postgres design, as built in `docs/object-store.md`, `docs/home-clone-durability.md`.)

| Path | What | Volume |
| --- | --- | --- |
| object store | attachments, run transcripts, the session archive, home-clone bundles, the memory mirror | an S3-compatible bucket: `objectStore.endpoint`, `bucket`, `region`, `credentials.existingSecret` |
| `/data/cache` (`WARDMAST_CACHE_ROOT`) | cloned repos and worktrees, rebuilt at boot (K8S-11, K8S-12) | `emptyDir`, or a generic `ephemeral` volume (`storage.cache.type`) |
| `/data` | `HOME`, output logs, previews | `emptyDir` |
| `/tmp` | `RELEASE_TMP`; the root filesystem is read-only | `emptyDir` |

The default render has no `PersistentVolumeClaim`. Leave `objectStore.credentials.existingSecret`
empty to use the ambient AWS chain (an IAM role on the service account:
`serviceAccount.annotations`). Do **not** point the bucket at node-local storage (a single-replica
MinIO on `local-path`): losing that node would lose the store (docs/object-store.md).
`objectStore.type=local` writes under `/data/objects` and is refused unless
`storage.data.persistence.enabled=true`.

`scheduling.preferNode` renders a **preferred** (never required) node affinity for a node
already holding a warm cache: if the node is gone the pod goes elsewhere and rebuilds.

## Secrets, by reference

| Variable | Values key | Reference forms |
| --- | --- | --- |
| `SECRET_KEY_BASE` | `secrets.secretKeyBase` | `existingSecret` + `key`, or `ref` (`SECRET_KEY_BASE_REF`) |
| `WARDMAST_CLOAK_KEY` | `secrets.cloakKey` | `existingSecret` + `key`, or `ref` (`WARDMAST_CLOAK_KEY_REF`) |
| `DATABASE_URL` / `WARDMAST_DB_PASSWORD` | `database.postgres.uri` / `.passwordSecret` | same |
| `WARDMAST_OBJECT_STORE_ACCESS_KEY_ID`, `_SECRET_ACCESS_KEY` | `objectStore.credentials` | a Secret, or `accessKeyIdRef` / `secretAccessKeyRef` |
| `TS_AUTHKEY` | `tailscale.authKey` | a Secret |
| later: the license | `extraSecretEnv` | an `existingSecret` + `key` or a `ref` |

A `ref` is `file:<path>`, `aws-sm:<id>[#key]`, `aws-ssm:<name>` or `keychain:...`
(`Archeto.SecretRefs.External`); a pointer wins over a value on the server. `file:` needs the
file mounted: use `extraVolumes` and `extraVolumeMounts`. Setting both `existingSecret` and
`ref` for one variable is a render error. A missing SECRET_KEY_BASE or cloak key is a render error.

`installId` is not a secret (an id `[a-z0-9]{16,64}`) but it must outlive the pod: a replacement
pod that invents a new one orphans the node containers labelled with the old. Give it as `value`,
or a Secret key mounted as `WARDMAST_INSTALL_ID_FILE`.

## Pod mode, replicas, strategy

The pod always runs `WARDMAST_POD_MODE=1` (K8S-14, `Archeto.PodMode`): `arb server deploy`,
`arb self-update` and the dashboard's Update button refuse (the image is the release; upgrade with
`helm upgrade`), the pod's own worker cap is `0`, `worker.placement` defaults to `remote_only`, the
install id comes from config, the memory root is mirrored to the object store and the server logs
to stdout.

`replicas` is **fixed at 1** and is not a value. On Postgres the K8S-13 lease (`Archeto.Leader`)
fences any second writer: an extra pod would start as a standby, answer `/readyz` 503 and run
nothing. `strategy.type=auto` renders:

* `Recreate` for `database.type=sqlite` (a second writer on one file is never acceptable;
  `RollingUpdate` is refused);
* `RollingUpdate` with `maxSurge: 1, maxUnavailable: 1` for Postgres: the new pod starts as a standby
  and takes the lease when the old pod releases it on its drain.

## Probes and drain

* Liveness: `GET /healthz`. It never touches the database, so a database outage never restarts the pod.
* Readiness: `GET /readyz` (503 while draining, with the database down, with a repo clone failing,
  and on a standby). `failureThreshold: 1` lets the drain's 503 pull the pod from the Service.
* Startup: `GET /healthz`, up to 150 s.
* `terminationGracePeriodSeconds: 30`. The drain is `Archeto.Shutdown`
  (`apps/archeto/lib/archeto/shutdown.ex`: `@default_drain_delay_ms` 5000, `@default_grace_ms` 25000;
  docs/kubernetes-probes-and-drain.md): readiness flips at once, the node stops after 5 s, the VM
  halts at 25 s. Kubernetes must allow more than the 25 s grace. If you raise `grace_ms`, raise
  `terminationGracePeriodSeconds` with it (the schema refuses less than 30).

## Priority

`archeto-server` has value **10000**, above everything it must outlive:

| Class | Value | Why |
| --- | --- | --- |
| `archeto-server` (this chart) | 10000 | losing the server stops the board and every run |
| the node controller class (`archeto-node`, `controller.priorityClass.value`) | 1000 | losing a node controller interrupts that node's runs |
| CI (the cluster's default) | 0 | batch work |
| the worker class (`archeto-node`, `placement.priorityClass.value`) | -100 | workers yield to everything |

CI therefore outranks Archeto workers (operator ruling) and the server outranks both, so the
scheduler evicts workers, then CI, before it would evict the server. It preempts lower classes
when it must be rescheduled (`PreemptLowerPriority`); set `priorityClass.preemptionPolicy=Never` to
make it wait instead. The chart refuses a `priorityClass.value` that does not exceed `priorityClass.ci`,
`nodeController` and `nodeWorker`: if your CI runs at a higher class, set `priorityClass.ci` to it.
The ceiling for a user-defined class is `1000000000`.

PriorityClass is cluster-scoped and shared. A second install in the same cluster sets
`priorityClass.create=false` and names the existing class in `priorityClass.name`.

## Reaching the server

The dashboard has its own login but no TLS, and `WARDMAST_BIND_ADDRESS` is `0.0.0.0` so probes
and a Service work: never expose the Service publicly. Pick one:

* **Tailscale sidecar** (`tailscale.enabled`): a userspace `tailscaled` (no `NET_ADMIN`) in the pod.
  `tailscale.authKey.existingSecret` holds the auth key (key `authkey`); the node's state lives in a
  Secret (`tailscale.state.secretName`, default `<release>-tailscale-state`, rendered empty and filled
  by the sidecar; the Role is limited to get/update/patch of that one Secret by name). `tailscale.hostname`
  is the machine name. With `tailscale.serve` (default) it serves `https://<hostname>.<tailnet>.ts.net`
  to the server's port with `tailscale serve`. List the logins that may sign in through it in
  `tailscale.dashboardLogins` (`WARDMAST_DASHBOARD_TAILSCALE_LOGINS`, docs/remote-access.md); an empty
  list means nobody enters by tailnet identity. Without `tailscale.enabled` none of this renders.
  ```sh
  read -rs K && printf %s "$K" | kubectl -n archeto create secret generic archeto-tailscale-auth --from-file=authkey=/dev/stdin
  ```
* **Service / Ingress** (`ingress.enabled`, `ingress.host`, `ingress.className`, `ingress.tls.secretName`):
  terminate TLS at the Ingress and mind the websocket timeouts (LiveView) in its annotations.

## Workers

Workers are **`remote_only` by default**: pod mode makes an unset `worker.placement` mean `remote_only`
and sets the pod's own worker cap to 0, so a run that cannot go to a node is held, not run on the
server pod (docs/kubernetes-probes-and-drain.md, `Archeto.PodMode`). The chart does not make
`archeto-node` a dependency: the node chart has fixed object names (one release per namespace),
is installed by a different role (a cluster-admin for the guardrails) and usually lives in a different
namespace. Install both, in this order:

1. Install this chart (above); note its https URL: the tailnet name, or the Ingress host.
2. Create the worker namespace, label it for Pod Security `restricted` and mint a join token for
   the node (`arb node add --kind cluster --format helm`, or the dashboard's "Add node" Helm tab; docs/remote-workers-k8s-runbook.md §4a).
3. Install the node chart with that URL:
   ```sh
   helm install <node> oci://ghcr.io/archeto/charts/archeto-node --version <same release> \
     -n archeto-workers --set primary.url=https://<this server's https URL> ...
   ```
   `primary.url` must be https with a verified chain: the node dials the primary itself, so an
   in-cluster `http://<release>.<ns>.svc:4848` Service URL will not do. A node outside the tailnet
   can use `reach.mode=tailscale` on the node chart to join it.

The `archeto-node` chart's worker and controller classes (-100, 1000) are the floors the server class is checked against.

## Upgrading and removing

`helm upgrade <release> oci://ghcr.io/archeto/charts/archeto --version <release> --reset-then-reuse-values`.
The pod's image is the release; there is no self-update. The dashboard's update banner and
`archeto server deploy --version vX` (run in the pod, e.g. through `kubectl exec`) print the exact
command for the new version instead of acting:

```sh
helm upgrade <release> oci://ghcr.io/archeto/charts/archeto --version X -n <namespace> \
  --reuse-values --set image.tag=vX
```

The chart gives the pod what that command needs: `ARCHETO_HELM_RELEASE`, `ARCHETO_HELM_NAMESPACE`,
`ARCHETO_CHART_REF` (`chartRef`, so a mirrored chart is named correctly) and `ARCHETO_IMAGE` (an
install pinned by `image.digest` also gets `--set image.digest=""`, which would otherwise win over
the tag). `archeto doctor` against the pod checks `/readyz`, that `/data` and `/data/cache` are
writable, that the bucket answers, and that the pod holds the leader lease; it skips the checks
that only describe a host install. See `docs/self-update.md`, "On Kubernetes". `helm uninstall` leaves your Secrets, the
bucket and the database; a shared PriorityClass goes with the release that created it
(`priorityClass.create=false` on every install after the first).

## Values

`values.yaml` documents every key and `values.schema.json` rejects unknown ones at every level. The
groups: `image`, `installId`, `server`, `database`, `secrets`, `objectStore`, `storage`, `resources`,
`terminationGracePeriodSeconds`, `probes`, `strategy`, `priorityClass`, `scheduling`, `service`,
`ingress`, `tailscale`, `serviceAccount`, `extraEnv`, `extraSecretEnv`, `extraVolumes`, `extraVolumeMounts`.

## Testing

```sh
scripts/helm-chart-check.sh           # helm lint --strict + helm template + kubeconform, both charts
cd apps/archeto && mix test test/archeto/server_chart_test.exs
```

`server_chart_test.exs` renders each `ci/` value set (when `helm` is on `PATH`) and asserts the
secrets, storage, pod-mode, probe, priority, tailscale and ingress contracts above. CI does not run
`ct install` on kind: a pod only starts with a real Postgres, a bucket and the Secrets above, so the
install rehearsal on a live cluster is K8S-17 (bd-9e1kvh), and moving an existing laptop install onto it is [docs/runbooks/migrate-to-kubernetes.md](../../docs/runbooks/migrate-to-kubernetes.md).
