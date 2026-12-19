# Running the server under Kubernetes: probes and SIGTERM drain

## Endpoints

Both are anonymous, cheap, and return no secrets or internals.

| Path | Meaning | Touches DB |
| --- | --- | --- |
| `GET /healthz` | Liveness. `200 {"status":"ok"}` while the BEAM and endpoint serve. | No |
| `GET /readyz` | Readiness. `200 {"status":"ok"}`, else `503 {"status":"unavailable","reason":"<draining\|database\|supervisors\|repos>"}` (`repos` adds `"repos":["<name>",...]`). | `SELECT 1` |

`/readyz` is 200 only when the node is not draining, the Repo answers a
trivial query, and these processes are running: `Archeto.PubSub` (event bus),
`Archeto.Board.Autopilot` (scheduler), `Archeto.Workflows.MergeQueueSupervisor`,
`Archeto.Workflows.DispatchQueueSupervisor` and `Archeto.Worker.Supervisor`
(`Archeto.Health`). It is also 503 (`reason: "repos"`, naming the repos) while
`Archeto.Repos.Provisioner` is still cloning or fetching the registered
`repo_paths` from their forges, or a clone failed (retried every 30 s).

### Repo provisioning and the cache root (K8S-11)

At boot the server clones each `repo_paths` entry whose `path` is missing from
its `"url"` (`{"path": "/cache/repos/app", "url": "https://github.com/acme/app.git"}`),
authenticated by the repo's scoped `git_credentials` entry, and `git fetch`es
the ones that already exist (a failed fetch of an existing checkout only logs).
Set `WARDMAST_CACHE_ROOT` to one volume: `<root>/repos` holds the repos
(`Paths.repos_root/0`) and `<root>/worktrees` the worktrees (the default
`worktree_root`), so the path-based alternates of a private clone stay on one
filesystem. An explicit `WARDMAST_WORKTREE_ROOT` still wins.

The cache root may be lost with the pod: with the `S3` object store, each
ticket's unpushed branch and checkpoint are mirrored there as thin bundles, and
the boot sweep rebuilds the home clones from them before the resume gate opens
(K8S-12, [home-clone-durability.md](home-clone-durability.md)).

## SIGTERM drain (`Archeto.Shutdown`)

1. Readiness flips to 503 (`reason: draining`) immediately, and
   `Worker.Dispatch.dispatch/2` and `resume/2` refuse with `{:error, :shutting_down}`.
2. After `drain_delay_ms` (default 5000) the node runs `init:stop/0`. Running
   workers shut down through their own path and are left `interrupted`; the next
   boot's `Workers.Reconciler` resumes them (unchanged).
3. If the orderly stop has not finished at `grace_ms` (default 25000) the VM halts.

Configure with `config :archeto, :shutdown, grace_ms: 25_000, drain_delay_ms: 5_000`.
The default total is under Kubernetes' 30s `terminationGracePeriodSeconds`.
To allow longer, raise **both** `terminationGracePeriodSeconds` on the pod and
`grace_ms` (keep `grace_ms` a few seconds lower than the pod value).

## Suggested probe settings

```yaml
terminationGracePeriodSeconds: 30
containers:
  - name: wardmast
    startupProbe:
      httpGet: { path: /healthz, port: 4848 }
      periodSeconds: 5
      failureThreshold: 30
    livenessProbe:
      httpGet: { path: /healthz, port: 4848 }
      periodSeconds: 10
      timeoutSeconds: 2
      failureThreshold: 3
    readinessProbe:
      httpGet: { path: /readyz, port: 4848 }
      periodSeconds: 5
      timeoutSeconds: 3
      failureThreshold: 1
```

Use `/healthz` for liveness so a database outage never restarts the pod; only
`/readyz` reacts to it. `failureThreshold: 1` on readiness lets the drain's 503 take
the pod out of the Service promptly.

## Coordinator sessions are unsupported in pod mode (K8S-16)

Browser/PTY coordinator sessions keep their raw transcript, tmux socket and PTY
on the server host, and the session runner shells out to a local `tmux`. A
server pod has an ephemeral per-replica filesystem and no tmux, so we decided
**not** to move those transcripts onto the object store: the session itself
cannot run there, so a durable transcript would have nothing to record. Run and
worker transcripts, prompts and the session-JSONL archive do use the object
store (K8S-10). Run coordinator sessions on a host-mode (SQLite) install.

`arb server doctor` warns about this in its `tmux` check when the server is the
Postgres flavour (`Archeto.Sessions.PodMode`).
