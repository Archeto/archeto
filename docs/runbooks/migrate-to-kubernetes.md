# Runbook: move the Archeto server from the laptop to the mesaana cluster

K8S-17 (bd-9e1kvh), epic bd-lmb978, launch spec 5. You follow this runbook once, by hand, to
move **your own server** (the primary: its database, cloak key, provider credentials, repo
clones, attachments and transcripts) from the laptop to the `mesaana` cluster, so work keeps
running with the laptop off.

**Not this runbook.** Moving a worker *node* between charts (`wardmast-node` to `archeto-node`)
is R6, [migrate-to-archeto-cluster.md](../migrate-to-archeto-cluster.md); it is done on mesaana
and is not repeated here. Installing and diagnosing the worker node is
[remote-workers-k8s-runbook.md](../remote-workers-k8s-runbook.md). Out of scope: multi-writer
correctness (PG-5), coordinator sessions in a pod (K8S-16), and other users' installs on
Kubernetes (PG-11, the Team install docs).

## Decisions (Ryan, 2026-12-19)

| | Decision | What it means below |
| --- | --- | --- |
| Q7 | **Bundled Postgres** | one Postgres in the `archeto` namespace on mesaana, next to the server pod; the *backup* is restore-checked in step 6.3 (a dry-run import into a throw-away database), and the cluster's own `pg_dump` is taken in step 10.1 and restore-checked in step 10.3 |
| Q8 | **Reuse the existing mesaana Garage** (`garage-0/1/2`) | a dedicated bucket, key and Secret for Archeto in that Garage; **no second object store**, and the chart's own object-store options stay unused |
| Q9 | **Two weeks** | the laptop install stays stopped but intact for 14 days after the cutover; section 10 has the dated removal step |

> **Two facts the decisions had to be made to fit (checked against the repo on 2026-12-19).**
> 1. `charts/archeto` has **no Postgres of its own**: it only takes a connection
>    (`database.postgres.*`). "Bundled" is therefore implemented here as one Postgres
>    StatefulSet in the same namespace, applied from step 4.4 below, not as a chart
>    subchart. If the chart later grows a subchart, replace step 4.4 and nothing else changes.
> 2. The repo has no Garage chart or manifest. Garage is reached as an S3 endpoint
>    (`objectStore.*`); the `garage` CLI calls in step 4.5 are the ones from the Garage
>    documentation for the version running on mesaana, to be checked against it.

> **Rehearsal status.** This runbook was written from the code and the docs and its commands,
> flags and chart keys are test-checked against them (`apps/archeto_cli/test/archeto_cli/migrate_to_kubernetes_runbook_test.exs`).
> It has **not** yet been rehearsed on a backup copy against a real cluster; the author's
> environment had no cluster. Do the rehearsal in "Rehearsal" at the end **before** the real
> cutover, and fill in its table. Steps whose command could not be exercised say so in a
> **Not rehearsed** line.

## Conventions

Every step has the same shape: the command, **Expect** (what it prints or does) and **Check**
(the one thing to verify before going on). If a Check fails, stop; do not go on.

```sh
# Set once per shell; every step uses them. Nothing here is a secret.
export NS=archeto                         # server namespace on mesaana
export REL=archeto                        # helm release name
export KCTX=mesaana                       # kubectl context
export VERSION=<release>                 # the laptop's release, from `archeto server version` (no leading v); chart and image must match it
export GARAGE_NS=<namespace of garage-0/1/2>   # the existing Garage on mesaana
export SC=<storage class>                 # from step 1.3
export UNIT=archeto.service               # the laptop unit; step 2.3 tells you if it is wardmast.service
export HOME_DIR="$HOME/.archeto"          # data home (R5 moved it here)
export WORK="$HOME/archeto-cutover-$(date +%F)"   # everything this runbook writes on the laptop
mkdir -p "$WORK" && chmod 700 "$WORK"
```

`archeto` is the CLI (`arb` is the same binary). Use `kubectl --context "$KCTX"` or
`kubectl config use-context "$KCTX"` once; the commands below assume the context is selected.
Never put a secret in a values file, a command line or shell history: the Secrets below are
created from stdin or from files in `$WORK` (mode 700) that you delete at the end.

## 1. Preconditions

### Step 1.1 - the tickets this depends on are closed

```sh
for t in bd-88j3e1 bd-a8ha4n bd-2n3eur bd-d7mksj bd-7tjl2e; do archeto ticket show "$t" --json | jq -r '"\(.id) \(.state)"'; done
```

**Expect:** five lines ending `closed`: PG-8 `bd-88j3e1` (the SQLite-to-Postgres import tool),
K8S-5 `bd-a8ha4n` (the server image), K8S-6 `bd-2n3eur` (the Helm chart), K8S-7 `bd-d7mksj`
(the Kubernetes-aware deploy) and K8S-15 `bd-7tjl2e` (the reschedule drill,
[server-pod-kill-drill.md](../server-pod-kill-drill.md)).
**Check:** none is anything but `closed`. Otherwise stop: a missing piece is not a thing to work around.

### Step 1.2 - the laptop, the chart and the image are one release, and the import tool exists in it

```sh
archeto server version && helm show chart oci://ghcr.io/archeto/charts/archeto --version "$VERSION" | grep -E '^(version|appVersion):' && archeto server db --help | head -3
```

**Expect:** the laptop's version, then `version: <same>` and `appVersion: <same>`, then the
`archeto server db import-sqlite` usage line.
**Check:** all three versions are equal. The import refuses a SQLite file that is not at **exactly**
the target release's migration head ([sqlite-to-postgres-import.md](../sqlite-to-postgres-import.md),
"What you need"). If the chart is newer than the laptop, upgrade the laptop first
(`archeto server deploy`, which migrates on boot) and run the laptop on it once.

### Step 1.3 - mesaana has room for the server pod and Postgres next to the workers

```sh
kubectl get nodes -o custom-columns=NAME:.metadata.name,CPU:.status.allocatable.cpu,MEM:.status.allocatable.memory,EPH:.status.allocatable.ephemeral-storage && kubectl top nodes && kubectl get storageclass && kubectl -n arbiter-workers describe resourcequota wardmast-workers | sed -n 1,20p
```

**Expect:** the node table, current usage, at least one storage class (note which is `(default)`), and
the workers' quota with what is used.
**Check:** the namespace needs, in total, **requests 1 CPU / 2 GiB** (server 500m / 1 GiB, which is the
chart default, plus Postgres 500m / 1 GiB) and **limits 3 GiB** memory, a **20 GiB** Postgres volume
(grow it to about 5 times the SQLite file, `ls -l ~/.archeto/arbiter.sqlite3`) and 5 GiB of node
ephemeral storage for `/data` plus 20 GiB for `/data/cache` (`storage.cache`). These must fit in what the
nodes have *free after* the worker quota (`archeto-node`'s `ResourceQuota` is for the worker namespace,
not this one). The server's `PriorityClass` outranks the workers, so a squeeze evicts workers first
([server chart README](../../charts/archeto/README.md), "Priority"). The Postgres volume must be on
**replicated or network storage**, not `local-path` if you want it to survive losing a node
([object-store.md](../object-store.md), "Do not put the store on node-pinned storage", applies to the
database as much as to the bucket); write the class name down as `$SC`.

### Step 1.4 - the cluster can run workers for this server (pod mode needs a registry)

```sh
archeto settings get nodes.registry && archeto node list
```

**Expect:** `nodes.registry` has a value (the private registry the server pushes run images to) and
`mesaana` is `online`.
**Check:** both. A pod-mode server has no podman, so it composes run images and pushes them to
`nodes.registry`; without one it **holds** every run that needs a build
([kubernetes-pod-mode-images.md](../kubernetes-pod-mode-images.md)). Set it first if empty.
The settings move with the database, so setting it now on the laptop carries it across.

### Step 1.5 - tools and access on the laptop

```sh
for c in kubectl helm jq openssl tailscale; do command -v "$c" >/dev/null && echo "ok $c" || echo "MISSING $c"; done; kubectl --context "$KCTX" auth can-i create statefulsets -n "$NS"; kubectl --context "$KCTX" auth can-i create priorityclasses
```

**Expect:** `ok` for each tool; `yes` for both `can-i` lines (the PriorityClass is cluster-scoped; the
first install creates it. If you cannot, ask the cluster-admin or set `priorityClass.create=false` and
name an existing class).
**Check:** no `MISSING`, no `no`.

## 2. Inventory of the current install

Write down what exists before anything changes. Each command only reads.

### Step 2.1 - data home, database file, size

```sh
ls -ld "$HOME_DIR" && ls -l "$HOME_DIR"/arbiter.sqlite3* && du -sh "$HOME_DIR"/* | sort -h | tail -15
```

**Expect:** the data home (`~/.archeto`), the database file (`arbiter.sqlite3`, the name R5 kept) with a
`-wal`/`-shm` pair while the server runs, and the biggest subdirectories (`releases`, `snapshots`,
`attachments`, `images`, ...).
**Check:** the database file is where `DATABASE_PATH` says (step 2.2). If `~/.wardmast` is the real directory
and `~/.archeto` does not exist, this install has not had R5 yet: stop and do
[migrate-to-archeto.md](../migrate-to-archeto.md) first.

### Step 2.2 - the environment file, with the secrets masked

```sh
sed -E 's/^([A-Z0-9_]*(KEY|SECRET|TOKEN|PASSWORD|URL)[A-Z0-9_]*)=.*/\1=<set>/' "$HOME_DIR/archeto.env" | tee "$WORK/archeto.env.masked"
```

**Expect:** the file with every secret-looking value replaced by `<set>`. Note these: `DATABASE_PATH`
(or the default), `ARCHETO_CLOAK_KEY` or `ARCHETO_CLOAK_KEY_REF` (inline or a pointer: `file:`,
`keychain:`; [secrets-at-rest.md](../secrets-at-rest.md)), `SECRET_KEY_BASE` or its `_REF`,
`ARCHETO_CLOAK_KEY_OLD` / `ARCHETO_CLOAK_KEY_GENERATION` (present only after a rotation,
[cloak-key-rotation.md](../cloak-key-rotation.md)), `ARCHETO_OUTPUT_LOG_ROOT`, `ARCHETO_CACHE_ROOT`,
`ARCHETO_PORT`, and `DATABASE_URL` if you are already on Postgres (then you do not need the import: stop).
**Check:** you can say where the cloak key is held. **If `ARCHETO_CLOAK_KEY_OLD` or
`ARCHETO_CLOAK_KEY_GENERATION` is set, the cluster needs all of them** (step 4.6 carries them).

### Step 2.3 - the service, and how the dashboard is reached today

```sh
systemctl --user status archeto.service --no-pager | head -8; ls ~/.config/autostart/ | grep -i -E 'archeto|arbiter|wardmast'; tailscale status --self --json | jq -r '.Self.DNSName'; archeto settings get nodes.public_url
```

**Expect:** the systemd user unit (`archeto.service`, or `wardmast.service` on an install that kept the old
name), any desktop autostart entry (`dev.arbiter.desktop.desktop`), the laptop's tailnet name, and
`nodes.public_url` (the https URL every node dials; it is a database setting and moves with the data).
**Check:** write down the unit name as `$UNIT` and the autostart file name; section 10 and the rollback use both.

### Step 2.4 - enrolled nodes, workspaces, repos and open work

```sh
archeto node list --json > "$WORK/nodes.json"; archeto workspace list; for w in $(archeto workspace list --json | jq -r ".data[].id"); do archeto config get repo_paths --json -w "$w" > "$WORK/repo_paths-$w.json"; done; archeto ticket list --json > "$WORK/tickets-before.json"; archeto worker list --json > "$WORK/open-runs-before.json"; jq -r 'input_filename, (.data // .nodes // . | length)' "$WORK/tickets-before.json" "$WORK/open-runs-before.json" "$WORK/nodes.json"
```

**Expect:** the nodes (`mesaana` and any host node), your workspaces, each repo's `path` and (if any) `url`,
every ticket with its state, and the runs that are live now, then a file name and a count for each of the
ticket, run and node lists. (`workspace list`, `ticket list` and `worker list` print `{"data": [...]}`, `node list`
prints `{"local": ..., "nodes": [...]}`, `attention` prints `{"attention": [...]}`: count the array, not the object.)
**Check:** each `repo_paths-<workspace>.json` lists a `path` for every repo. Each path must become `/data/cache/repos/<name>`
on the cluster with a `url` the forge can clone (steps 6.6 and 7.4). Every node other than the cluster ones is a
separate move: a host node dials the old URL and must be re-pointed (step 7.7).

### Step 2.5 - provider credentials, attachments and transcripts

```sh
ls -ld ~/.claude/.credentials.json ~/.codex/auth.json "$HOME_DIR"/attachments 2>&1; grep -E '^(WARDMAST|ARCHETO)_OUTPUT_LOG_ROOT=' "$HOME_DIR/archeto.env" || echo "output logs: default ~/dev/arbiter-worker-logs"; find "${LOGROOT:-$HOME/dev/arbiter-worker-logs}" -maxdepth 1 -name '*.log' | wc -l
```

**Expect:** which provider credential *files* still exist, the attachments directory, and the output-log
directory with a count of its `*.log` transcripts (the directory also holds `.prompt`, `.jsonl.gz`, `.prepush/`
and `.subagents/` entries; only `<run_id>.log` is uploaded, as `RunLogStore.migrate/1` does). The `provider_credentials` rows are in the database and move with it,
encrypted with the cloak key. Files like `~/.claude/.credentials.json` do not move: the server-side
`claude` in the pod logs in again (step 7.6).
**Check:** set `LOGROOT` to the output-log directory (from the env file or the default) and write down the
`*.log` count; the object-store upload in step 6.5 must report the same number of transcripts.

## 3. Backup, and a restore check, before anything changes

### Step 3.1 - an online, integrity-checked SQLite backup, and the cloak key kept off the laptop

```sh
cd "$HOME_DIR" && WARDMAST_BACKUP_SRC="$HOME_DIR/arbiter.sqlite3" WARDMAST_BACKUP_DEST="$WORK/arbiter-pre-cutover.sqlite3" "$(readlink -f current)/bin/archeto" eval Archeto.Release.Backup.eval_from_env
```

**Expect:** one JSON line with `"ok":true` and the backup's path and byte size. The copy is a `VACUUM INTO`
snapshot of the live database, integrity-checked before it gets its final name
([self-update.md](../self-update.md), "The database backup"). Nothing is stopped.
**Check:** `ls -l "$WORK/arbiter-pre-cutover.sqlite3"` is within a few percent of the live file's size.
Also copy `$HOME_DIR/archeto.env` and the cloak key (the env value or the `keychain`/`file` item it points
at) to your password manager **now**: losing the key makes every stored secret unreadable.

### Step 3.2 - restore check: the backup imports cleanly into a throw-away Postgres

This is the same dry run you will do against the real database in step 6.4; running it here proves
the *backup* is restorable before you depend on it. It needs the Postgres from section 4, so it is
done there (step 6.3, against `$WORK/arbiter-pre-cutover.sqlite3`). For now, record the digest:

```sh
sha256sum "$WORK/arbiter-pre-cutover.sqlite3" | tee "$WORK/backup.sha256"
```

**Expect:** one line `<hash>  <path>`.
**Check:** the file exists in `$WORK` and a copy is on a second machine or drive. (A backup that only lives
on the laptop being moved is not a backup.)

## 4. Prepare the cluster

Nothing in this section touches the laptop's data. It can be done days ahead and repeated.

### Step 4.1 - namespace

```sh
kubectl create namespace "$NS" && kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=baseline pod-security.kubernetes.io/warn=restricted && kubectl get ns "$NS"
```

**Expect:** `namespace/archeto created`, `labeled`, and the namespace `Active`.
**Check:** `Active`. (`baseline` enforced, `restricted` only warned: the Tailscale sidecar and Postgres
run as the images define; the server pod itself already meets `restricted`.)

### Step 4.2 - the Secrets for the server (cloak key, SECRET_KEY_BASE) taken from the laptop's env file

```sh
f="$HOME_DIR/archeto.env"; cloak=""; sbase=""; val() { grep -E "^$1=" "$f" | tail -1 | sed -E "s/^[^=]*=//; s/^[\"']//; s/[\"']\$//"; }; cloak="$(val ARCHETO_CLOAK_KEY)"; [ -n "$cloak" ] || cloak="$(val WARDMAST_CLOAK_KEY)"; [ -n "$cloak" ] || cloak="$(val ARB_CLOAK_KEY)"; sbase="$(val SECRET_KEY_BASE)"; [ -n "$sbase" ] || sbase="$(val WARDMAST_SECRET_KEY_BASE)"; { printf 'secret-key-base=%s\ncloak-key=%s\n' "$sbase" "$cloak"; } > "$WORK/server-secrets.env" && chmod 600 "$WORK/server-secrets.env" && kubectl -n "$NS" create secret generic archeto-secrets --from-env-file="$WORK/server-secrets.env" && awk -F= '{print $1" length="length($0)-length($1)-1}' "$WORK/server-secrets.env"
```

**Expect:** `secret/archeto-secrets created` and `secret-key-base length=64`, `cloak-key length=44` (a 32-byte
base64 key is 44 characters).
**Check:** both lengths are non-zero and the cloak key is 44. (R5 keeps the `*_CLOAK_KEY*` variables under their
`WARDMAST_` names in `archeto.env`, [migrate-to-archeto.md](../migrate-to-archeto.md), so the command falls back from
`ARCHETO_CLOAK_KEY` to `WARDMAST_CLOAK_KEY` and `ARB_CLOAK_KEY`; if the length is `0`, run `grep -i cloak "$HOME_DIR/archeto.env"`
for the name your file uses.) The cloak key is **the laptop's**, not a new
one: the encrypted columns are copied byte for byte and only the same key reads them. The
`SECRET_KEY_BASE` is reused too, so signed tokens and dashboard sessions stay valid. If the env file holds
`ARCHETO_CLOAK_KEY_REF` / `WARDMAST_CLOAK_KEY_REF` (a `keychain:` or `file:` pointer) instead of the value, fetch the value once with
the tool the pointer names (`secret-tool lookup service <service> account <account>`) and put it in
`$WORK/server-secrets.env` by hand. **Not rehearsed:** a laptop whose key is a keychain pointer.

### Step 4.3 - the Postgres password and the database URI Secret

```sh
PGPASS="$(openssl rand -hex 24)" && kubectl -n "$NS" create secret generic archeto-pg --from-literal=password="$PGPASS" && printf 'postgres://archeto:%s@archeto-postgres.%s.svc:5432/archeto?sslmode=disable' "$PGPASS" "$NS" | kubectl -n "$NS" create secret generic archeto-db --from-file=uri=/dev/stdin && unset PGPASS && kubectl -n "$NS" get secret archeto-pg archeto-db
```

**Expect:** two Secrets created (`archeto-pg` for Postgres itself, `archeto-db` holding the URI the server
and the import use).
**Check:** both listed. The URI uses `sslmode=disable` because the traffic stays inside the namespace on the
cluster network; if your cluster policy requires TLS between pods, use `database.postgres.sslCa` and
`sslmode=verify-full` instead ([postgres-operations.md](../postgres-operations.md), "TLS").

### Step 4.4 - the bundled Postgres (Q7)

```sh
kubectl -n "$NS" apply -f - <<EOF
apiVersion: v1
kind: Service
metadata: {name: archeto-postgres}
spec:
  clusterIP: None
  selector: {app: archeto-postgres}
  ports: [{name: pg, port: 5432}]
---
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: archeto-postgres}
spec:
  serviceName: archeto-postgres
  replicas: 1
  selector: {matchLabels: {app: archeto-postgres}}
  template:
    metadata: {labels: {app: archeto-postgres}}
    spec:
      securityContext: {runAsUser: 999, runAsGroup: 999, fsGroup: 999}
      containers:
        - name: postgres
          image: postgres:17
          env:
            - {name: POSTGRES_USER, value: archeto}
            - {name: POSTGRES_DB, value: archeto}
            - {name: PGDATA, value: /var/lib/postgresql/data/pgdata}
            - name: POSTGRES_PASSWORD
              valueFrom: {secretKeyRef: {name: archeto-pg, key: password}}
          ports: [{containerPort: 5432}]
          readinessProbe: {exec: {command: [pg_isready, -U, archeto]}, periodSeconds: 5}
          resources: {requests: {cpu: 500m, memory: 1Gi}, limits: {memory: 2Gi}}
          volumeMounts: [{name: data, mountPath: /var/lib/postgresql/data}]
  volumeClaimTemplates:
    - metadata: {name: data}
      spec:
        accessModes: [ReadWriteOnce]
        storageClassName: $SC
        resources: {requests: {storage: 20Gi}}
EOF
kubectl -n "$NS" rollout status statefulset/archeto-postgres --timeout=180s
```

**Expect:** `service/archeto-postgres created`, `statefulset.apps/archeto-postgres created`, then
`statefulset rolling out ... successfully rolled out`.
**Check:** `kubectl -n "$NS" exec archeto-postgres-0 -- psql -U archeto -c 'select version()'` prints
`PostgreSQL 17.x`. The role is the database's superuser, which the import needs
(`SET session_replication_role`, and `CREATEDB` for the dry run, per sqlite-to-postgres-import.md). Pin
the image by digest if you keep this beyond the cutover. **Not rehearsed:** this manifest.

### Step 4.5 - the dedicated bucket, key and Secret in the existing Garage (Q8)

```sh
kubectl -n "$GARAGE_NS" exec garage-0 -- /garage bucket create archeto-server && kubectl -n "$GARAGE_NS" exec garage-0 -- /garage key create archeto-server-key && kubectl -n "$GARAGE_NS" exec garage-0 -- /garage bucket allow --read --write --owner archeto-server --key archeto-server-key && kubectl -n "$GARAGE_NS" exec garage-0 -- /garage bucket info archeto-server
```

**Expect:** the bucket created, a key pair printed once (`Key ID` and `Secret key`), the permission granted,
and `bucket info` listing `archeto-server-key` with read, write and owner. Set `GARAGE_NS` to the namespace
`garage-0/1/2` run in first.
**Check:** `bucket info` shows the key. Do **not** reuse another service's key or bucket: this one is
Archeto's alone, so its blast radius and its removal (step 10) are clean. The bucket holds
secret-bearing data (transcripts, session archives); keep it private ([object-store.md](../object-store.md),
"Redaction"). **Not rehearsed:** the `garage` subcommands and flags; check them against
`garage --help` for the version on mesaana.

### Step 4.6 - the object-store Secret, and any extra cloak-key variables

```sh
read -rp "Key ID: " KID; read -rsp "Secret key: " KSEC; echo; kubectl -n "$NS" create secret generic archeto-objects --from-literal=access-key-id="$KID" --from-literal=secret-access-key="$KSEC"; unset KID KSEC; kubectl -n "$NS" get secret archeto-objects
```

**Expect:** `secret/archeto-objects created`.
**Check:** listed with 2 data items. If step 2.2 found `ARCHETO_CLOAK_KEY_OLD` / `ARCHETO_CLOAK_KEY_GENERATION`,
also add the old key to `archeto-secrets` (`kubectl -n "$NS" patch secret archeto-secrets ...`) and list both
under `extraSecretEnv` / `extraEnv` in the values file below; a missing one leaves a generation unreadable.

### Step 4.7 - access: the Tailscale sidecar, and the values file kept out of the repo

```sh
read -rs K && printf %s "$K" | kubectl -n "$NS" create secret generic archeto-tailscale-auth --from-file=authkey=/dev/stdin; unset K; mkdir -p ~/.config/archeto && install -m 600 /dev/null ~/.config/archeto/mesaana-server-values.yaml && openssl rand -hex 16
```

**Expect:** `secret/archeto-tailscale-auth created` (paste a reusable, pre-authorised Tailscale auth key;
nothing is echoed), then 32 hex characters: the **install id**.
**Check:** the values file exists with mode 600 **outside any git checkout**, and you have the install id.
Fill the file (keys are the chart's; unknown keys are an install error):

<!-- chart: archeto -->
```yaml
# ~/.config/archeto/mesaana-server-values.yaml (mode 600, not in a repo; NO secret values: Secrets are referenced by name)
installId:
  value: "<the 32 hex characters from above>"   # keep it: a replacement pod must reuse it
server:
  host: archeto-server.<tailnet>.ts.net          # PHX_HOST: the tailnet name below
secrets:
  secretKeyBase: {existingSecret: archeto-secrets}
  cloakKey: {existingSecret: archeto-secrets}
database:
  type: postgres
  postgres:
    uri: {existingSecret: archeto-db}
objectStore:
  type: s3
  endpoint: http://<garage service>.<garage namespace>.svc:3900
  bucket: archeto-server
  region: garage
  pathStyle: true
  credentials:
    existingSecret: archeto-objects
storage:
  cache:
    type: emptyDir
    size: 20Gi
tailscale:
  enabled: true
  hostname: archeto-server
  authKey: {existingSecret: archeto-tailscale-auth}
  dashboardLogins: ["<your tailnet login>"]
```

The new hostname is **not** the laptop's, so the laptop and the cluster can both be on the tailnet at once
(rehearsal, rollback). The Garage S3 port is 3900 and its region is the one in Garage's `s3_api`
section (default `garage`); path-style is required. Check the Service name with
`kubectl -n "$GARAGE_NS" get svc`. The dashboard has no TLS of its own: reach it only through the
tailnet (`tailscale.serve`), never a public Service.

## 5. Freeze

From here the laptop is the system of record until step 6.2; after it the cluster is. Pick a quiet
hour. **Nothing is written on the cluster side yet.**

### Step 5.1 - pause the scheduler and wait for quiet

```sh
archeto scheduler pause && archeto scheduler wait --timeout 3600 --interval 10
```

**Expect:** `paused`, then status lines `draining` with the in-flight work, and finally exit 0 when
`quiescent` (paused, nothing in flight).
**Check:** `archeto scheduler status` says `quiescent`. A pause stops only new *board* dispatches; CI fix
passes, merge resolvers and review rounds already running finish first, which is what `wait` is for
([scheduler.ex](../../apps/archeto_cli/lib/archeto_cli/cmd/scheduler.ex) moduledoc). If `wait` exits 124,
read what is still in flight; do not stop the server under a live merge.

### Step 5.2 - record the open runs and the board

```sh
archeto worker list --json > "$WORK/open-runs-frozen.json"; archeto ticket list --json > "$WORK/tickets-frozen.json"; archeto attention --json > "$WORK/attention-frozen.json"; jq '.data | length' "$WORK/open-runs-frozen.json" "$WORK/tickets-frozen.json"; jq '.attention | length' "$WORK/attention-frozen.json"
```

**Expect:** three counts, in the order runs, tickets, attention items. The first should be `0`, or list only runs that are parked or waiting.
**Check:** you can account for every entry in `open-runs-frozen.json` (`.data[]`). A run that cannot finish is interrupted
by the stop and **resumed by the cluster server's reconciler** at first boot; note its ticket id.

### Step 5.3 - stop the laptop server and fingerprint what is left

```sh
systemctl --user stop "$UNIT" && ! systemctl --user is-active --quiet "$UNIT" && ! curl -fsS --max-time 3 http://127.0.0.1:4848/healthz >/dev/null 2>&1 && echo stopped && sha256sum "$HOME_DIR"/arbiter.sqlite3 | tee "$WORK/laptop-sqlite-at-freeze.sha256" && ls "$HOME_DIR"/arbiter.sqlite3-wal 2>&1
```

**Expect:** `stopped`, the SHA-256 of the database file, and `No such file` for the `-wal` (a clean stop
checkpoints it).
**Check:** the WAL file is gone. This hash is the rollback's proof that the laptop data is untouched
(step 9.1). Do **not** `systemctl disable` the unit: it must stay installed (step 9) until section 10.
Also stop the dev server or the desktop shell if it autostarts the server.

## 6. Move the data

### Step 6.1 - an import pod: the Postgres release image, the database URI, the cloak key and the bucket, and a scratch volume

```sh
kubectl -n "$NS" apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata: {name: archeto-import, labels: {app: archeto-import}}
spec:
  restartPolicy: Never
  securityContext: {runAsUser: 10001, runAsGroup: 10001, fsGroup: 10001, runAsNonRoot: true}
  containers:
    - name: import
      image: ghcr.io/archeto/archeto-server:$VERSION
      command: [sleep, "86400"]
      env:
        - {name: ARCHETO_DATA_HOME, value: /data}
        - {name: ARCHETO_OUTPUT_LOG_ROOT, value: /import/output-logs}
        - {name: ARCHETO_OBJECT_STORE, value: s3}
        - {name: ARCHETO_OBJECT_STORE_ENDPOINT, value: "http://<garage service>.<garage namespace>.svc:3900"}
        - {name: ARCHETO_OBJECT_STORE_BUCKET, value: archeto-server}
        - {name: ARCHETO_OBJECT_STORE_REGION, value: garage}
        - {name: ARCHETO_OBJECT_STORE_PATH_STYLE, value: "true"}
        - {name: ARCHETO_OBJECT_STORE_ACCESS_KEY_ID, valueFrom: {secretKeyRef: {name: archeto-objects, key: access-key-id}}}
        - {name: ARCHETO_OBJECT_STORE_SECRET_ACCESS_KEY, valueFrom: {secretKeyRef: {name: archeto-objects, key: secret-access-key}}}
        - {name: DATABASE_URL, valueFrom: {secretKeyRef: {name: archeto-db, key: uri}}}
        - {name: ARCHETO_CLOAK_KEY, valueFrom: {secretKeyRef: {name: archeto-secrets, key: cloak-key}}}
        - {name: SECRET_KEY_BASE, valueFrom: {secretKeyRef: {name: archeto-secrets, key: secret-key-base}}}
      volumeMounts: [{name: scratch, mountPath: /import}, {name: data, mountPath: /data}]
  volumes:
    - {name: scratch, emptyDir: {sizeLimit: 20Gi}}
    - {name: data, emptyDir: {sizeLimit: 5Gi}}
EOF
kubectl -n "$NS" wait --for=condition=Ready pod/archeto-import --timeout=180s && kubectl -n "$NS" exec archeto-import -- /opt/archeto/bin/archeto version
```

**Expect:** `pod/archeto-import created`, `condition met`, and the release version.
**Check:** the pod's version equals `$VERSION`. The laptop has no Postgres release (its escript carries no
driver), which is why the import runs inside the cluster from the server image, the same
`Archeto.Release.DbImport` that `archeto server db import-sqlite` drives from a host with one.

### Step 6.2 - migrate the empty database, and copy the backup and the frozen database in

```sh
kubectl -n "$NS" exec archeto-import -- /opt/archeto/bin/archeto eval 'Archeto.Release.migrate()' && kubectl -n "$NS" cp "$HOME_DIR/arbiter.sqlite3" archeto-import:/import/arbiter.sqlite3 && kubectl -n "$NS" cp "$WORK/arbiter-pre-cutover.sqlite3" archeto-import:/import/backup.sqlite3 && kubectl -n "$NS" exec archeto-import -- sh -c 'sha256sum /import/*.sqlite3'
```

**Expect:** the migration prints nothing and exits 0, `kubectl cp` is silent, and two hashes.
**Check:** the hash of `/import/arbiter.sqlite3` equals `$WORK/laptop-sqlite-at-freeze.sha256` (the copy is
bit-exact), and `/import/backup.sqlite3` equals `$WORK/backup.sha256`. Do **not** start the server against the
database yet: a boot writes rows and the import wants an empty one.

### Step 6.3 - restore check: dry-run the *backup* into a throw-away database

```sh
kubectl -n "$NS" exec archeto-import -- env WARDMAST_IMPORT_SQLITE=/import/backup.sqlite3 WARDMAST_IMPORT_DRY_RUN=1 WARDMAST_IMPORT_BACKUP=0 /opt/archeto/bin/archeto eval 'Archeto.Release.DbImport.eval_from_env()' | tee "$WORK/dry-run-backup.json" | jq '{ok, dry_run: .report.dry_run, rows: .report.rows, checks: [.report.checks[] | .name]}'
```

**Expect:** progress lines on stderr (`copying <table>` and `  <table>: N rows`, one pair per table), then
`"ok": true`, `dry_run: true`, a row total, and the checks `row_counts`, `checksums`, `ticket_transitions`,
`foreign_keys`, `cloak_decrypt`, `boot_smoke` ([sqlite-to-postgres-import.md](../sqlite-to-postgres-import.md),
"What the import checks"). The scratch database is dropped.
**Check:** `ok` is `true`. This proves the backup is restorable *and* that the cloak key in the cluster
decrypts it (`cloak_decrypt`). A refusal names the check (`schema_not_at_head`, `target_not_migrated`,
`replication_role`, ...); fix it using that doc's table and run again. Note the time: it sizes the downtime.

### Step 6.4 - the real import of the frozen database

```sh
kubectl -n "$NS" exec archeto-import -- env WARDMAST_IMPORT_SQLITE=/import/arbiter.sqlite3 WARDMAST_IMPORT_BACKUP=0 /opt/archeto/bin/archeto eval 'Archeto.Release.DbImport.eval_from_env()' 2> "$WORK/import-progress.txt" | tee "$WORK/import-report.json" | jq '{ok, rows: .report.rows, checks: .report.checks}'
```

**Expect:** exit 0 and `"ok": true`; `import-progress.txt` has one `  <table>: N rows` line per table;
`checks` lists the verifications above each with a passing status. This is the one-way step: it
verifies **row counts and an order-independent checksum per table**, computed on both sides, plus no
duplicate or missing `ticket_transitions`, no orphan row, a sampled Cloak decrypt and a boot smoke
(`Archeto.Release.DbImport`). Its backup of the SQLite file is skipped here (`WARDMAST_IMPORT_BACKUP=0`)
because step 3.1 and the laptop's own untouched file are the backups.
**Check:** `jq -e .ok "$WORK/import-report.json"` exits 0. If it fails midway, follow "If it stops or
fails" in sqlite-to-postgres-import.md (`--resume`, or `--reset`, or drop and re-migrate the database
for a failed *verification*) and do not start the server. Keep `import-progress.txt`: its per-table counts are your
record.

### Step 6.5 - upload the attachments and the transcripts to the Garage bucket

```sh
LOGROOT="${LOGROOT:-$HOME/dev/arbiter-worker-logs}"; if [ -d "$HOME_DIR/attachments" ]; then kubectl -n "$NS" cp "$HOME_DIR/attachments" archeto-import:/data/attachments; else echo "no attachments directory: nothing to copy"; fi && kubectl -n "$NS" exec archeto-import -- mkdir -p /import/output-logs && find "$LOGROOT" -maxdepth 1 -name '*.log' -printf '%P\0' | tar -C "$LOGROOT" --null -T - -cf - | kubectl -n "$NS" exec -i archeto-import -- tar -C /import/output-logs -xf - && kubectl -n "$NS" exec archeto-import -- /opt/archeto/bin/archeto eval 'Archeto.Release.migrate_attachments()' && kubectl -n "$NS" exec archeto-import -- /opt/archeto/bin/archeto eval 'Archeto.Release.migrate_run_logs()'
```

**Expect:** `attachments: copied N, already stored 0, failed 0` then
`run logs: uploaded M, already stored 0, failed 0`. Both are idempotent: run them again and they
report `copied 0` / `uploaded 0` and everything under `already stored`. Keys land under
`attachments/<workspace_id>/<sha256>.<ext>` and `runs/<run_id>/...` ([object-store.md](../object-store.md)).
With no attachments directory the first line says `copied 0`.
**Check:** `failed` is `0` in both, and `M` equals the `*.log` count from step 2.5 (only `*.log` files are copied, so the
`.prompt`, `.jsonl.gz` and `.subagents` entries are left out on purpose). List a sample:
`kubectl -n "$GARAGE_NS" exec garage-0 -- /garage bucket info archeto-server` shows a non-zero object count.
Re-run on a non-zero `failed`. **Not rehearsed:** the transcript upload (`migrate_run_logs`, added by
this ticket and unit-tested against a fake store, never against Garage).

### Step 6.6 - list every repo's clone URL for the cluster (read-only; step 7.4 applies it)

```sh
for f in "$WORK"/repo_paths-*.json; do echo "== $f"; jq -r 'to_entries[] | .value as $v | [.key, (if ($v | type) == "object" then ($v.path // "NO-PATH") else $v end), (if ($v | type) == "object" then ($v.url // "NO-URL") else "NO-URL" end)] | @tsv' "$f"; done | tee "$WORK/repo-urls.txt"
```

**Expect:** one row per repo: its name, its laptop path and the forge URL, or `NO-URL`. (A `repo_paths` entry can be a bare path string instead of an object; it is listed with `NO-URL`.) Nothing is changed: this
step only reads files in `$WORK`, because the laptop's database must stay exactly as it was for the rollback.
**Check:** no row says `NO-URL`; write the clone URL for any that does
(`https://github.com/<owner>/<name>.git`). On the cluster each repo's `path` becomes `/data/cache/repos/<name>` (step 7.4).
The forge credentials the clone uses are the scoped `git_credentials` entries in the database
([git-credentials.md](../git-credentials.md)); the server clones at boot and `/readyz` stays 503 with
`reason: repos` until every clone succeeds ([kubernetes-probes-and-drain.md](../kubernetes-probes-and-drain.md)).

## 7. Start on the cluster

### Step 7.1 - install the chart (do not wait for Ready yet)

```sh
helm install "$REL" oci://ghcr.io/archeto/charts/archeto --version "$VERSION" -n "$NS" -f ~/.config/archeto/mesaana-server-values.yaml
```

**Expect:** `STATUS: deployed` and the chart's NOTES (the `helm upgrade` line for later, and the dashboard URL).
There is no `--wait`: the imported repo paths are the laptop's, so the pod cannot be **Ready** until step 7.4
fixes them (`/readyz` is 503 with `reason: repos` while a clone fails). Migrations run at boot inside the
leader; the database is already at head, so this is a no-op.
**Check:** `helm -n "$NS" status "$REL"` says `deployed`.

### Step 7.2 - the pod has started (liveness, not readiness)

```sh
kubectl -n "$NS" rollout status deploy/"$REL" --timeout=30s; kubectl -n "$NS" get pod -l app.kubernetes.io/instance="$REL" -o wide && kubectl -n "$NS" exec deploy/"$REL" -c server -- wget -qO- localhost:4848/healthz
```

**Expect:** the pod `Running` with the server and the Tailscale sidecar containers (`rollout status` may say it is
waiting for Ready, which is expected until step 7.4), and `{"status":"ok"}` from `/healthz`, which answers without
touching the database ([kubernetes-probes-and-drain.md](../kubernetes-probes-and-drain.md)).
**Check:** `/healthz` is `ok`. If the pod is in `CrashLoopBackOff`, `kubectl -n "$NS" logs deploy/"$REL" -c server`
names the missing variable or the database error (a wrong cloak key shows up as the import's `cloak_decrypt`, not here).

### Step 7.3 - reach it from your machine

```sh
export ARB_HOST="https://archeto-server.<tailnet>.ts.net"; kubectl -n "$NS" exec deploy/"$REL" -c server -- archeto mcp token mint --tier coordinator; read -rs ARB_TOKEN; export ARB_TOKEN; archeto server version
```

**Expect:** a token printed once (paste it at the silent prompt), then the **cluster** server's version, equal to `$VERSION`.
**Check:** the version answers over the tailnet name. From here until step 9 or the end of the runbook, every
`archeto` command in this shell talks to the cluster; `unset ARB_HOST ARB_TOKEN` to talk to the laptop again.
**Not rehearsed:** whether `mcp token mint` works through `kubectl exec` (it proves operator identity over a local
socket, [remote-access.md](../remote-access.md)); if it refuses, use `archeto dashboard login` in the pod (step 7.6)
the same way and mint the token from the dashboard.

### Step 7.4 - repos and the install-wide URL

Repeat the first two commands for each repo in `$WORK/repo-urls.txt` and each workspace:

```sh
archeto config set repo_paths.<repo>.path /data/cache/repos/<repo> -w <workspace> --force; archeto config set repo_paths.<repo>.url https://github.com/<owner>/<repo>.git -w <workspace> --force; archeto settings set nodes.public_url "$ARB_HOST"; archeto settings get nodes.public_url; archeto scheduler status
```

**Expect:** one `config set` pair per repo (`--force` is required: the imported repos already hold their laptop `path`, and `archeto config set` refuses to overwrite a non-empty value without it), `nodes.public_url` now the cluster server's https URL, and the scheduler
`paused` (the pause is part of the imported data, so the cluster starts paused).
**Check:** the pod turns **Ready** within a minute or two as the repos clone (step 7.5). The clone uses the scoped
`git_credentials` entries from the database ([git-credentials.md](../git-credentials.md)).

### Step 7.5 - readiness probes green, and the doctor clean

```sh
kubectl -n "$NS" wait --for=condition=Ready pod -l app.kubernetes.io/instance="$REL" --timeout=300s && kubectl -n "$NS" exec deploy/"$REL" -c server -- wget -qO- localhost:4848/readyz && archeto server doctor --all && archeto ticket list --json | jq '.data | length'
```

**Expect:** `condition met`, `{"status":"ok"}` from `/readyz`, then the doctor's checks grouped with **no `fail`** (exit 0), then
the ticket count. Pod mode adds `pod mode: install id`, `pod mode: node images`, `pod mode: PTY sessions` (unsupported, K8S-16),
the object store (a `put`, `head` and `delete` of a probe object in the Garage bucket) and that the pod holds the leader
lease ([server-image.md](../server-image.md), "Pod mode"); checks that only describe a host install are skipped.
**Check:** the ticket count equals `jq '.data | length' "$WORK/tickets-frozen.json"`, and the object-store line is `ok`. A `503` from
`/readyz` names what is not ready: `database`, `repos`, `supervisors` or `draining`, or the pod is a standby that does not
hold the lease (look for a second pod; the chart runs exactly one).

### Step 7.6 - provider logins that were files on the laptop

```sh
kubectl -n "$NS" exec deploy/"$REL" -c server -- archeto dashboard login
```

**Expect:** a one-time link (120 s, single use) that starts with `http://127.0.0.1:4848`. `dashboard login` mints over the
server host's local operator socket, not over `ARB_HOST`, so it has to run **in the pod** (on the laptop the server is stopped and it
fails). Replace that prefix with `$ARB_HOST` and open it over the tailnet name, go to Accounts, and for each provider
whose credential was a laptop file (step 2.5) sign in again; the rows that were in `provider_credentials` arrived with the
database and need nothing.
**Check:** every account you use shows healthy in the dashboard and `archeto server doctor --all` has no
credential `fail`. Codex and Claude *worker* logins come from the database, not from the pod's disk
([remote-workers-k8s-runbook.md](../remote-workers-k8s-runbook.md), section 8.1). The server pod's own `~/.claude` is
an `emptyDir`: a pod restart loses a file login, so prefer logins held in the database.

### Step 7.7 - re-point the nodes at the new server

```sh
helm -n arbiter-workers upgrade mesaana oci://ghcr.io/archeto/charts/archeto-node --version "$VERSION" --reset-then-reuse-values --set primary.url="$ARB_HOST" --wait && archeto node show mesaana
```

**Expect:** the helm upgrade of the **existing** `mesaana` release (the chart move itself is R6,
[migrate-to-archeto-cluster.md](../migrate-to-archeto-cluster.md); this only changes `primary.url`), then `archeto node show mesaana`
with `state: online` once the controller reconnects (its backoff is up to about 30 s; see the drill's
"reconnect lag", [server-pod-kill-drill.md](../server-pod-kill-drill.md)).
**Check:** `online`. The node's credential row is in the imported database, so the node needs no new join
token. `reach.mode` must reach the new URL: the controller needs https with a verified chain, so an
in-cluster `http://` Service URL will not do. A host node (step 2.4) is re-pointed by editing its `ARB_PRIMARY_URL`
([remote-workers-runbook.md](../remote-workers-runbook.md)) and restarting it.

## 8. Smoke test: one small ticket from Ready to merged on a cluster worker

### Step 8.1 - resume the scheduler on the cluster and file a one-line ticket

```sh
archeto ticket create "Smoke: migration to mesaana" --description "Add the line 'cluster smoke ok' to docs/cluster-smoke.md." --acceptance "docs/cluster-smoke.md contains the line 'cluster smoke ok'" --difficulty D0 --priority P3 --json | jq -r .id | tee "$WORK/smoke-id" && archeto ticket promote "$(cat "$WORK/smoke-id")" && archeto scheduler resume
```

**Expect:** a new ticket id, the ticket in Ready, and the scheduler running.
**Check:** `archeto scheduler status` says `running` and `archeto ticket show "$(cat "$WORK/smoke-id")" --json | jq -r .state` is `queued` (Ready).
(`archeto ticket ready` lists ready tickets and ignores an id; `promote` is the verb that moves a ticket from Backlog to Ready. A
feature with no acceptance criteria is refused, hence `--acceptance` and `--difficulty D0`. In a workspace with several repos and no
`default_repo`, add `--repo <owner>/<name>` to `ticket create`.) Use a scratch repo or a repo you can revert in.

### Step 8.2 - it runs on a cluster worker and merges

```sh
archeto worker list && kubectl -n arbiter-workers get pods -w --request-timeout=0 | head -20
```

**Expect:** the ticket with a live run; a worker pod in `arbiter-workers` going `Pending`, `Running`, `Completed`;
the PR opened by the cluster server and merged by its gate.
**Check:** `archeto ticket show "$(cat "$WORK/smoke-id")" --json | jq -r .state` reaches `closed`, the line is in the
repo on the forge, and `archeto worker show "$(cat "$WORK/smoke-id")"` shows the run's transcript (served from the Garage
bucket after the pod's disk is gone). A run that is **held** is the pod-mode `nodes.registry` or
placement gate: read the run's note (`archeto attention`).

## 9. Rollback

You have two weeks (Q9). The laptop install is **stopped but intact**: its database file's hash was recorded
at the freeze, nothing wrote to it afterwards, and the unit is still installed.

Decide first whether the cluster server has **accepted writes** you care about. The import is one way: rolling
back to the laptop **loses everything written on Postgres since the cutover** (tickets, runs, comments,
settings) unless you carry it back by hand (step 9.2). Before step 8 there is nothing to lose.

### Step 9.1 - stop the cluster server and prove the laptop data is untouched

```sh
archeto scheduler pause && archeto scheduler wait --timeout 3600 && archeto ticket list --json > "$WORK/tickets-cluster-final.json" && helm -n "$NS" uninstall "$REL" && sha256sum -c "$WORK/laptop-sqlite-at-freeze.sha256"
```

**Expect:** run in the shell where `ARB_HOST` points at the **cluster**: the cluster scheduler paused and quiescent, its final
ticket list saved (step 9.2 needs it), `release "archeto" uninstalled` (the Secrets, the Postgres StatefulSet and its
volume, and the bucket are left, so nothing is destroyed), and `<path>: OK`.
**Check:** `OK`, and `$WORK/tickets-cluster-final.json` is non-empty. A failure of the hash means the laptop file changed after the
freeze: restore it from `$WORK/arbiter-pre-cutover.sqlite3` (verify it first with `sha256sum -c "$WORK/backup.sha256"`),
stop, and write down what changed.

### Step 9.2 - reconcile the tickets changed on the cluster

```sh
jq -r --slurpfile before "$WORK/tickets-frozen.json" '($before[0].data | map({(.id): .state}) | add // {}) as $f | .data[] | select($f[.id] != .state) | [.id, .state, .title] | @tsv' "$WORK/tickets-cluster-final.json" | tee "$WORK/changed-on-cluster.tsv" | wc -l
```

**Expect:** a count, and in `changed-on-cluster.tsv` every ticket whose state differs from `tickets-frozen.json` plus every ticket that did
not exist at the freeze (id, new state, title). Review it as a diff, not as a script: nothing carries writes from Postgres
back to SQLite. (**Not rehearsed:** it assumes `ticket list --json` is `{"data": [...]}` holding objects with `id`, `state` and `title`; adjust
the field names if yours differ.)
**Check:** for each line, act on the laptop once it is running (step 9.4): a ticket the cluster **closed because its PR
merged** is merged in the forge, so `archeto ticket close <id>` on the laptop; a ticket the cluster **created** is created
again on the laptop (`archeto ticket create "<title>" --description ...`); a ticket that is **in progress** on the cluster has its branch
on the forge or its checkpoint in the bucket (`bundles/`): reopen it on the laptop and let it resume. **Comments and runs written on the
cluster are not carried back**; the bucket keeps their transcripts until step 10. If it is unclear what the cluster
did, read it from the retained Postgres volume with `psql` rather than guess.

### Step 9.3 - bring the laptop install back with its data

```sh
systemctl --user start "$UNIT" && sleep 15 && archeto server doctor && archeto settings get nodes.public_url
```

**Expect:** the unit active, the doctor with no `fail`, and `nodes.public_url` the **laptop's** URL (the database
that came back never had the cluster's value).
**Check:** `archeto server version` answers on the laptop and `archeto ticket list --json | jq '.data | length'` equals
`jq '.data | length' "$WORK/tickets-frozen.json"`. The scheduler on the laptop is still `paused` (the freeze set it):
resume it only after step 9.4.

### Step 9.4 - re-point the nodes back, apply the reconciliation, and resume

```sh
unset ARB_HOST ARB_TOKEN; helm -n arbiter-workers upgrade mesaana oci://ghcr.io/archeto/charts/archeto-node --version "$VERSION" --reset-then-reuse-values --set primary.url="https://<laptop tailnet name>" --wait && archeto node show mesaana && archeto scheduler resume
```

**Expect:** the node `online` against the laptop, then the scheduler `running`. Apply the decisions from step 9.2 first.
**Check:** `archeto node list` shows `mesaana` online and `archeto attention` shows nothing new. Host nodes
re-pointed in step 7.7 are pointed back the same way. Leave the cluster's Postgres, `archeto-secrets` and the bucket where they are
for the rest of the two weeks so a second attempt starts from the same state (a second attempt needs a fresh
import: `DROP DATABASE archeto; CREATE DATABASE archeto;`, migrate, step 6 again).

## 10. Decommission the laptop install

Do this only after **two weeks** on the cluster with no rollback. The date is the cutover date plus 14 days.

### Step 10.1 - the removal date and a last backup of the cluster

```sh
echo "$(date -d '+14 days' +%F)" | tee "$WORK/laptop-removal-date" && kubectl -n "$NS" exec archeto-postgres-0 -- pg_dump -U archeto -Fc archeto > "$WORK/archeto-cluster-$(date +%F).dump" && ls -l "$WORK"/archeto-cluster-*.dump
```

**Expect:** the removal date (14 days from the cutover; write it in your calendar), and a custom-format dump of the cluster's
database in `$WORK`.
**Check:** the dump is non-empty; restore-check it before the laptop goes (step 10.3).
Run a dump at least weekly until you have a scheduled one: **a Postgres backup job is not part of this runbook**
and is a follow-up (the chart's Postgres is yours to back up, [postgres-operations.md](../postgres-operations.md), "Backups").

### Step 10.2 - the date has passed: stop the laptop from starting the server

```sh
[ "$(date +%F)" \> "$(cat "$WORK/laptop-removal-date")" ] && systemctl --user disable --now "$UNIT" && rm -f ~/.config/autostart/dev.arbiter.desktop.desktop && systemctl --user is-enabled "$UNIT"
```

**Expect:** the date test passes (otherwise nothing runs and it exits non-zero), the unit disabled and stopped,
the desktop autostart entry removed, and `disabled` printed by `is-enabled`.
**Check:** `disabled`, and after a reboot or login `archeto server version` (with `ARB_HOST` unset) does **not** answer on the laptop.
Use the autostart file name you wrote down in step 2.3.

### Step 10.3 - restore-check the cluster dump, then retire the laptop data

```sh
kubectl -n "$NS" exec -i archeto-postgres-0 -- sh -c 'createdb -U archeto archeto_restore_check && pg_restore -U archeto -d archeto_restore_check' < "$WORK"/archeto-cluster-*.dump && kubectl -n "$NS" exec archeto-postgres-0 -- psql -U archeto -d archeto_restore_check -tAc 'select count(*) from issues' && kubectl -n "$NS" exec archeto-postgres-0 -- dropdb -U archeto archeto_restore_check
```

**Expect:** the restore runs without error and the `issues` count equals `archeto ticket list --json | jq '.data | length'`
(on the cluster) or more. Only then retire the laptop data: keep `$WORK` and `~/.archeto/snapshots` on the second drive;
`~/.archeto` itself is removed **by you**, by hand, after you have checked the dump restores. Nothing in this runbook deletes it.
**Check:** the count matches. Then clean up: `kubectl -n "$NS" delete pod archeto-import --ignore-not-found` (it exits by itself after a day),
delete `$WORK/server-secrets.env`, and keep `archeto-secrets`, `archeto-db`, `archeto-objects` and `archeto-tailscale-auth`: the server needs them.

## Rehearsal (do this before the real cutover)

Do the whole runbook once against a **copy**, then roll back:

1. Use the backup from step 3.1 as the "laptop": run sections 4 and 6 into namespace `archeto-rehearsal` (set `NS`, a second
   bucket `archeto-rehearsal` in Garage and a second Tailscale hostname), with the **laptop server still running**: the
   backup is the source, the live file is never opened.
2. Run sections 7 and 8 (a smoke ticket on a scratch repo). Run `archeto server doctor` and the `/readyz` check.
3. Run section 9 to the end against it: uninstall, the hash check, and bring the laptop back (it never stopped).
4. `kubectl delete namespace archeto-rehearsal`, delete the rehearsal bucket and key in Garage, and drop the hostname.

Fill this in; an empty row means that step has not been rehearsed.

| Step | Date | Result | Notes |
| --- | --- | --- | --- |
| 4.4 Postgres StatefulSet | | | |
| 4.5 Garage bucket and key | | | |
| 6.3 dry run of the backup | | | |
| 6.4 import, checks | | | |
| 6.5 attachments and transcripts | | | |
| 7.1-7.5 install, probes, doctor | | | |
| 7.7 node re-point | | | |
| 8 smoke ticket | | | |
| 9 rollback | | | |

## Later

Once the paid tier enforces limits, this install needs the internal Team build (TEAM C1), because cluster workers
are remote execution. That is a licence change on the cluster (`extraSecretEnv`), not a step here.
