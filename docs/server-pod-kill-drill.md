# Server pod kill drill (K8S-15, bd-7tjl2e)

What happens to live cluster runs when the **server** pod is deleted, how long the server takes
to come back, and what `fence_after` / restart-time budget that supports. Design: bd-1ox9yn §3.4.

The drill is `scripts/e2e/server-pod-kill-drill.sh`; its harness self-test (fake kubectl, no
cluster) is `scripts/e2e/server-pod-kill-drill-test.sh`. Neither runs in `mix test` or CI. The
numbers below are placeholders until the coordinator runs the drill on k3d and fills them in.

## What the code does today (read this before interpreting numbers)

Two independent clocks run on the **node agent** (the `archeto-node` controller) whenever the
primary is away. The server's own clock (`Liveness.lost_after_s`, default `fence_after_s + 30`) is
not involved: it restarts with the server.

| Situation | Agent clock | Default | Code |
| --- | --- | --- | --- |
| Socket open, no `hb_ack` (half-open: force-deleted pod, node loss, a proxy that holds it) | **self-fence** at `last_ack + fence_after` | 60 s (30-90, `nodes.fence_after_s`, from `hello_ok`) | `NodeAgent.Connection.heartbeat/1` -> `Backend.K8s.fence_all/0` |
| Socket closed (graceful pod delete: the BEAM closes it on SIGTERM) | **restart grace** at `last_ack + restart_grace` | 180 s, fixed | `Connection.arm_restart_grace/1`, `:restart_grace_fence`; `Nodes.Liveness.restart_grace_s/0` |
| Agent reconnects (backoff 1 s doubling to 30 s, jitter) and sends `hello` | the primary answers each run `known`, `hold` or `unknown` | | `Nodes.Session.hello_verdicts/2` |
| `unknown` | the agent **quiesces** the run: the pod is deleted with its grace period | `grace_s` 120 s | `Connection.attach_runs/2` -> `Backend.K8s.quiesce/1` -> `Controller.cancel(collect: true)` |
| `hold` (only for agents that advertise `caps.run_hold`) | the run stays up until the primary adopts it | | `Connection` `adopt`, `Nodes.Adoption` |

Consequences, by code reading (the drill measures each; tickets below):

* **Adoption does not exist for cluster runs.** `Backend.K8s` advertises neither `run_hold` nor
  `run_adopt` and `adopt/1` is `{:error, :unsupported}`, so after *any* server restart every live
  cluster run is answered `unknown` and quiesced, then collected/resumed by `Nodes.Recovery` and
  `Workers.Reconciler`. Expected drill result today: `adopted = 0`. Ticket **bd-671hxe**.
* **The work tree is an `emptyDir`.** Its only off-pod copy is the snapshotter's checkpoint bundle,
  relayed by the controller to the primary (`PodChannel.Upstream`, `retry: false`). The snapshotter
  uploads every `snapshot_interval_s` (300 s) and, on SIGTERM, once more, retrying for
  `grace_s - 15 s` (105 s) (`priv/k8s_pod/snapshotter`). A pod deleted while the primary is down,
  or while the primary refuses the upload, falls back to the previous periodic checkpoint.
* **The primary refuses uploads for a run its new session does not know** (404,
  `NodeCheckoutController.authorize/2` -> `Session.checkout_context/2`) until `Nodes.Recovery` opens
  a recovery for it, and the cluster backend reports no `retained` work. Whether the salvage upload
  of a quiesced cluster run lands is exactly what the `marker_after` column tells. Ticket **bd-zeyh6x**.

## Setup

1. A k3d (or kind) cluster with both charts: `charts/archeto` (the server; Postgres + object store
   for pod mode, `docs/kubernetes-probes-and-drain.md`) and `charts/archeto-node` (the controller,
   `docs/remote-workers-k8s-runbook.md` §4a). The node shows `online` in `arb node list`, and
   `arb server doctor` is green. Set `ARB_HOST` / `ARB_TOKEN` so `arb` reaches the server.
2. N tickets in a drill workspace whose placement is the cluster node (`worker.placement`), each
   told to run a cheap agent that keeps a counter in the work tree, e.g. (model `haiku`):

   > In the repo root, run `i=0; while [ $i -lt 360 ]; do i=$((i+1)); echo $i >> drill-marker.txt; sleep 5; done`
   > in the foreground, do not commit, and do nothing else. When it ends, stop.

   The marker is the measurement: `marker_before` is read from the pod before the kill,
   `marker_after` from the pod that holds the run afterwards; one tick is about 5 s of work.
   Any agent that appends an integer per line to `drill-marker.txt` works, including a fake.
3. Preflight, then the drill:

   ```sh
   scripts/e2e/server-pod-kill-drill.sh --check --context k3d-drill --tickets bd-a,bd-b,bd-c
   scripts/e2e/server-pod-kill-drill.sh --context k3d-drill --tickets bd-a,bd-b,bd-c \
     --warmup-s 330 --fence-after-s 60 --out-dir drill-graceful
   ```

   `--dry-run` prints the kubectl/helm/arb plan without any cluster. The default `--warmup-s 90`
   leaves a run with no periodic checkpoint yet; use >= `snapshot_interval_s` (300) + margin to see
   the loss a fence causes against a real checkpoint.

## The matrix to run

| # | Flags | Answers |
| --- | --- | --- |
| 1 | (default: graceful, no outage) | `R_graceful`: restart time with a warm image; adopted vs collected |
| 2 | `--kill force` | `R_force`: restart time incl. the 30 s leader-lease TTL (`Leader`, Postgres standby); half-open socket -> `fence_after` |
| 3 | `--outage-s 100` | an outage under `restart_grace`: adopted/collected, work lost |
| 4 | `--outage-s 200` | over `restart_grace` (180): the agent fences, pods deleted while the primary is down |
| 5 | `--outage-s 320` | over `restart_grace + grace_s - 15` (285): the final snapshot upload cannot land |
| 6 | #1 with `--fence-after-s 90` and `nodes.fence_after_s=90` set on the server | the effect of the larger fence on the force case |

Run each three times; use the median and the worst. Clean state between runs (finish or stop the
tickets, wait for the node to be `online`).

## Results (coordinator fills in)

`results.json` fields: `restart_time_s` (pod delete -> a new pod uid is Ready **and** `/readyz`
answers through the API server's service proxy, 1 s resolution), `boot_time_after_scale_up_s`,
`adopted`, `collected_resumed`, `quiesced_not_resumed`, `runs[].{classification, marker_before,
marker_after, lost_ticks, work_lost}`, `evidence.*` (controller log counts of `fenced`,
`does not know run`, `holding run`, disconnects; server log counts of `adopt` / `recover`).
`work_lost` is `"unknown"` for `quiesced_not_resumed` (the work is not in a pod any more: check the
ticket's home clone with `arb worker show`).

| Run | restart_time_s | adopted | collected_resumed | quiesced_not_resumed | lost ticks (max) |
| --- | --- | --- | --- | --- | --- |
| 1 graceful | `<R_graceful>` | | | | |
| 2 force | `<R_force>` | | | | |
| 3 outage 100 | | | | | |
| 4 outage 200 | | | | | |
| 5 outage 320 | | | | | |

## Budgets (formulas; the numbers fill in from the table)

Notation: `H` = heartbeat 10 s, `B` = agent reconnect delay (backoff <= 30 s plus `hello`, measure it
from the controller log), `R` = server restart time (the table), `F` = `fence_after`,
`G` = `restart_grace` = 180 s (fixed), `g` = pod `grace_s` = 120 s, `S` = `snapshot_interval_s` = 300 s,
`D` = shutdown drain = 5 s (`Archeto.Shutdown`).

| Budget | Formula | With defaults |
| --- | --- | --- |
| No fence on a **half-open socket** (force kill, node loss) | `R_force + B + H < F` | `R_force + B < 50 s` at F = 60; `< 80 s` at F = 90: only a very fast restart fits, so treat a half-open outage as fencing |
| No fence on a **closed socket** (graceful delete, the normal case) | `R_graceful + B + H < G` | `R_graceful + B < 170 s` |
| No lost run state, once adoption exists (bd-671hxe) | the two rows above | |
| No lost *work* with today's code (runs are quiesced) | the salvage upload must land: `R + B <= G + g - 15` and the upload accepted | `R + B <= 285 s`, else up to `S` = 300 s of work is lost (previous periodic checkpoint) |
| Pod grace vs final upload | snapshotter window `g - 15` must cover `R + B` after the fence | 105 s |

Recommendation (the numbers pending the drill):

* **`fence_after`**: keep the default **60 s** unless `R_force + B + H` measures above 50 s; then
  set `ceil(R_force_p95 + B + H + 10)` up to the **90 s** cap (`nodes.fence_after_s`). It only governs
  the half-open-socket case; do not raise it to cover restarts that close the socket cleanly, that
  is `restart_grace`'s job.
* **Server restart-time budget (SLO)**: `R_graceful_p95 <= G - B - H - margin` (about 120 s with
  defaults) and `R_force_p95 + B + H <= F`. Size the chart's `startupProbe`, image pre-pull and
  cache root (a cold K8S-11 clone keeps `/readyz` at 503 `repos`) to hit it, and keep
  `terminationGracePeriodSeconds` (30) above the drain (`D` + `grace_ms` 25 s).
* **`restart_grace`** (180 s, not configurable): if `R_graceful_p95 + B + H` is close to it, it must
  become a cluster-node setting (bd-zeyh6x).

## Code paths involved

* **Remote self-fence**: `Archeto.NodeAgent.Connection` (`heartbeat/1`, `lost/2`, `arm_restart_grace/1`,
  `handle_info(:restart_grace_fence)`), thresholds in `Archeto.Nodes.Liveness`,
  `Archeto.NodeAgent.Backend.K8s.fence_all/0`.
* **Adoption on boot**: `Archeto.Nodes.Recovery.await/1` -> `Archeto.Nodes.Adoption.attempt/3`
  (`Worker.Dispatch.adopt/2`), `Nodes.Session.hello_verdicts/2` / `adoptable/2`,
  `Boot.ReconcileSweep`, `Workers.Reconciler`; the cluster backend's missing `adopt/1`.
* **The emptyDir snapshot upload**: `apps/archeto/priv/k8s_pod/snapshotter` (periodic, SIGTERM final,
  retry window), `PodChannel.Upstream` -> `PUT /nodes/runs/:run/checkout`
  (`ArchetoWeb.NodeCheckoutController`), `Session.checkout_context/2`, `K8s.Controller` (`exit`
  held for the snapshotter, `durable_checkout/1`), `PodSpec` (`work` emptyDir, `terminationGracePeriodSeconds`).

## Limits of the drill

* One server replica, one node controller. A Postgres install uses a RollingUpdate standby and the
  `Leader` lease (TTL 30 s): a graceful delete releases the lease on drain, a force delete waits it out.
* `restart_time_s` includes image pull and schedule time on a cold node; run once to warm, then measure.
* The marker is read with `kubectl exec` into the pod's `snapshotter` container; a pod that is
  already Terminating cannot be read, so its `marker_after` is empty.
* A worker with no `drill-marker.txt` yields `marker_*: null` and `work_lost: "unknown"`.
