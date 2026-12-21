# Server pod kill drill (K8S-15, bd-7tjl2e)

What happens to live cluster runs when the **server** pod is deleted, how long the server takes
to come back, and what `fence_after` / restart-time budget that supports. Design: bd-1ox9yn §3.4.

The drill is `scripts/e2e/server-pod-kill-drill.sh`; its harness self-test (fake kubectl, no
cluster) is `scripts/e2e/server-pod-kill-drill-test.sh`. Neither runs in `mix test` or CI. The restart
times below were measured by the coordinator on k3d; the adoption numbers wait on bd-yprynn.

## What the code does today (read this before interpreting numbers; the fence rows are before bd-zeyh6x and the adoption bullet before bd-671hxe, see the next sections)

Two independent clocks run on the **node agent** (the `archeto-node` controller) whenever the
primary is away. The server's own clock (`Liveness.lost_after_s`, default `fence_after_s + 30`) is
not involved: it restarts with the server.

| Situation | Agent clock | Default | Code |
| --- | --- | --- | --- |
| Socket open, no `hb_ack` (half-open: force-deleted pod, node loss, a proxy that holds it) | **self-fence** at `last_ack + fence_after` | 60 s (30-90, `nodes.fence_after_s`, from `hello_ok`) | `NodeAgent.Connection.heartbeat/1` -> `Backend.K8s.fence_all/0` |
| Socket closed (graceful pod delete: the BEAM closes it on SIGTERM) | **restart grace** at `last_ack + restart_grace` | 180 s, fixed | `Connection.arm_restart_grace/1`, `:restart_grace_fence`; `Nodes.Liveness.restart_grace_s/0` |
| Agent reconnects (backoff 1 s doubling to 30 s, jitter) and sends `hello` | the primary answers each run `known`, `hold` or `unknown` | | `Nodes.Session.hello_verdicts/2` |
| `unknown` | the agent **quiesces** the run: the pod is deleted with its grace period | `grace_s` 120 s | `Connection.attach_runs/2` -> `Backend.K8s.quiesce/1` -> `Controller.cancel(collect: true)` |
| `hold` (only for agents that advertise `caps.run_hold`: the cluster controller does since bd-671hxe) | the run stays up until the primary adopts it | | `Connection` `adopt`, `Nodes.Adoption` |

Consequences, by code reading (the drill measures each; tickets below):

* **Adoption did not exist for cluster runs** (before bd-671hxe; see "What bd-671hxe changed").
  `Backend.K8s` advertised neither `run_hold` nor `run_adopt` and `adopt/1` was
  `{:error, :unsupported}`, so after *any* server restart every live cluster run was answered
  `unknown` and quiesced, then collected/resumed by `Nodes.Recovery` and `Workers.Reconciler`.
  Expected drill result then: `adopted = 0`.
* **The work tree is an `emptyDir`.** Its only off-pod copy is the snapshotter's checkpoint bundle,
  relayed by the controller to the primary (`PodChannel.Upstream`, `retry: false`). The snapshotter
  uploads every `snapshot_interval_s` (300 s) and, on SIGTERM, once more, retrying for
  `grace_s - 15 s` (105 s) (`priv/k8s_pod/snapshotter`). A pod deleted while the primary is down,
  or while the primary refuses the upload, falls back to the previous periodic checkpoint.
* **The primary refuses uploads for a run its new session does not know** (404,
  `NodeCheckoutController.authorize/2` -> `Session.checkout_context/2`) until `Nodes.Recovery` opens
  a recovery for it, and the cluster backend reports no `retained` work. Whether the salvage upload
  of a quiesced cluster run lands is exactly what the `marker_after` column tells. Ticket **bd-zeyh6x**.

## What bd-zeyh6x changed (the three data-loss paths)

The drill is what confirms each path below; its numbers for `--outage-s` below and above
`restart_grace` are **not yet recorded** (the coordinator runs the matrix on k3d; see "Results").
What the code now does, by reading and by test:

1. **Self-fence deleted the pod while the primary was away.** `Backend.K8s.fence_all/0` now calls
   `Controller.fence/2`, which **holds** the pod for `fence_hold_s` (controller `timeouts`,
   default 1800 s, `archeto-node` chart `worker.timeouts.fence_hold_s`; 0 restores the old delete
   at once) and only then deletes it with `grace_s`. The worker keeps running meanwhile; the pod's
   `activeDeadlineSeconds` (`max_wall_s` + 1800) still bounds it. A primary that returns inside
   the hold answered `hello` with `unknown` (before bd-671hxe; now it answers `hold`, and the
   fenced run is refused adoption and collected the same way), the agent quiesces the run
   (`cancel collect: true` deletes with grace, at once even if fenced) and the snapshotter's
   SIGTERM upload now lands against a live primary, so the work lost is **zero**, not up to
   `snapshot_interval_s`. A `known` verdict (the session survived: a network blip) clears the fence
   (`attach/2`, `attach_all/2`). Tests: `controller_test.exs` "fence holds the pod ...",
   `backend/k8s_test.exs` "fence_all holds ...".
   Residual loss: an outage longer than `fence_hold_s` + the snapshotter's window
   (`grace_s - 15`) = 1800 + 105 s falls back to the last periodic checkpoint, as before.
2. **Uploads for a run the new session does not know were refused (404).** Confirmed by reading:
   `Session.checkout_context/2` answers only for a held stream or a `:pulling` recovery, the k8s
   backend never reports `retained`, so `Session.recover/4` for a cluster run waits in `:waiting`
   for a `retained` event that never comes and never reaches `:pulling`. `Nodes.Salvage.context/3`
   now lets `PUT /nodes/runs/:run/checkout` and `/transcripts` (not the seed or session reads)
   accept a cluster node's upload when the run's **live** row names the calling node and a home
   clone exists. Tests: `salvage_test.exs`, `node_checkout_salvage_test.exs`.
   The upload is also taken when the node has **no session** yet (its controller has not
   reconnected after the primary restart; `Salvage.context_for_node/3`, bd-19pjjy): a fenced run's
   final upload used to 404 then and the run resumed from the periodic checkpoint. Test:
   `node_checkout_salvage_test.exs` "after a fence and a primary restart".
   A `:review` run's salvage context is `read_only?: true` (its checkout upload is a 403, as on the
   regular path). `Nodes.Recovery` no longer times a cluster run out at the machine-node budget
   (60 s), which stamped the row `node_lost` (refusing the in-flight final upload) and let the
   Reconciler resume from the stale home clone: for a cluster node `Session.recover/4` settles
   on the pod's `exit` (which follows the snapshotter's final upload) and the node's budget is
   `cluster_settle_ms` (150 s: `grace_s` + margin). Tests: `session_test.exs`,
   `recovery_test.exs` ("a cluster run is settled by its pod's exit ...").
3. **Fence on a short blip.** A fence no longer destroys anything: pods keep running through a
   half-open socket's `fence_after`, and a reconnect whose `hello_ok` says `known` resumes them
   untouched. `restart_grace` stays fixed at 180 s: with the hold it no longer bounds data loss for
   cluster nodes, only how long the agent waits before it starts the `fence_hold_s` clock, so
   making it configurable (candidate c) is not needed.

## What bd-671hxe changed (adoption)

The cluster controller now advertises `run_hold`/`run_adopt` (`Backend.K8s.adopt/1` ->
`K8s.Controller.adopt/2`). That changes what the drill should report: a live Claude run whose
outage stays under `restart_grace` (and, with the socket left open, under `fence_after`) is
**adopted**, in the same pod (same uid) and run row, by a new Worker. The drill numbers for it
are **not yet recorded** (see "Results"). What the code does, by reading and by test:

* **Hold.** The restarted primary answers `hold` for a run with a live row on the node. The agent
  leaves it out of `attach_all`, so its pod keeps running, unattached: no output is pushed and
  nothing is deleted. The primary's hold lasts `hold_ms` (150 s), and a hold nobody claims is
  quiesced as an `unknown` run was.
* **Adopt.** `Nodes.Recovery` (`Nodes.Adoption.attempt/3`) starts a Worker that asks the node for
  the run. The controller answers `run.ready` with `adopted: true` and re-attaches the log
  follower at the cursor the old primary acknowledged. Replay is at-least-once: frames sent but
  not yet acknowledged when the socket closed are sent again (a machine node's graceful stop is
  exact, through `stdout_offset`).
* **Refused, then collected as before** (quiesced with `grace_s`, the snapshotter's SIGTERM
  upload accepted by `Nodes.Salvage`):
  * `fenced`: the outage passed `restart_grace`, or `fence_after` with the socket open, and
    bd-zeyh6x's fence holds the pod. `hello` says `fenced: true`, so the primary starts no
    Worker for it.
  * `deadline`: the run's `max_wall_s` is spent.
  * `no_cursor`: the controller restarted during the outage too, so nothing tells it how much
    output the primary already has. Reading from the start would duplicate it.
  * A run that is not running (pending, starting, terminating, exited).
  * Codex runs: only Claude runs are adoptable (`Nodes.Adoption.eligible/1`).
* **Tests:** `controller_adoption_test.exs` (hold, adopt, the refusals, hold expired, a controller
  restart under a held run), `backend/k8s_test.exs`, `session_cluster_test.exs` ("held cluster
  runs"), `recovery_test.exs`, and end to end `remote_cluster_test.exs` ("adoption across a
  primary restart").

Expected drill results with it, by matrix row:

* **Rows 1 and 3:** `adopted` = the runs live at the kill, and no lost ticks.
* **Row 2, with the default `fence_after` of 60 s:** `collected_resumed`. A force kill's measured
  `R_force + B_max + H` is 72 s, so the agent fences first. With 90 s (row 6) it is adopted.
* **Rows 4 and 5:** `collected_resumed` (fenced).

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
   scripts/e2e/server-pod-kill-drill.sh --check --context k3d-drill --node <node-name> --tickets bd-a,bd-b,bd-c
   scripts/e2e/server-pod-kill-drill.sh --context k3d-drill --node <node-name> --tickets bd-a,bd-b,bd-c \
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

## Results

`results.json` fields: `restart_time_s` (pod delete -> a new pod uid is Ready **and** `/readyz`
answers through the API server's service proxy, 1 s resolution), `boot_time_after_scale_up_s`,
`adopted`, `collected_resumed`, `quiesced_not_resumed`, `runs[].{classification, marker_before,
marker_after, lost_ticks, work_lost}`, `evidence.*` (controller log counts of `fenced`,
`does not know run`, `holding run`, disconnects; server log counts of the real adoption lines
`adopted by a new Worker` / `adopted its run`, of `Nodes.Recovery` lines, and of `crashed` lines
as their own number). `work_lost` is `"unknown"` for `quiesced_not_resumed` (the work is not in a
pod any more: check the ticket's home clone with `arb worker show`). A drill whose runs do not all
start within `--start-timeout-s` is aborted **before** the kill (`"killed": false`,
`"aborted": "never_started"`, exit 1), and `--check` refuses a node that is not `health: ready`,
is degraded, has a blocked pull or reports no published worker image.

First measurements: the coordinator's laptop k3d, 2026-12-19, v0.6.72 charts and images, fake
agent (raw files in the coordinator's `notes/k8s15-drill-2026-12-19/`; PR #1930).

| Run | restart_time_s (pod delete -> Ready + /readyz) | adopted | collected_resumed | quiesced_not_resumed | lost ticks |
| --- | --- | --- | --- | --- | --- |
| 1 graceful (3 runs) | 11.7 / 12.2 / 13.6 (the script said 12) | not measured | not measured | not measured | not measured |
| 2 `--kill force` (3 runs) | 33.9 / 32.1 / 33.3 (about +20 s: the 30 s leader-lease TTL) | not measured | not measured | not measured | not measured |
| 3 `--outage-s 100` | 107.3 (7.1 after scale-up) | not measured | not measured | not measured | not measured |
| 4 `--outage-s 200` (graceful and force) | 207.3 (7.1 after scale-up) | not measured | not measured | not measured | not measured |
| 5 `--outage-s 320` | not run | | | | |

**What was observed beyond the restart time**

* The controller fenced at 180 s as predicted (`node agent fenced: no primary for 180s; stopping
  its runs`) for every outage >= 200 s.
* **Reconnect lag.** The controller's backoff caps at about 25-28 s: after the server was Ready the
  controller reconnected 5 s later after the 100 s outage and 20+ s later after the 200 s outage.
  The agent's view of the outage is `R + B`, not `R`.
* The fence was logged **twice** per outage (11:18:50 / 11:19:03 and 11:23:10 / 11:23:39). Cause: a
  reconnect that opened the socket and was then lost (a join/upgrade/hello error while the server
  was still coming up) re-armed the restart-grace timer with a zero delay. Fixed in this PR
  (`Connection`: one fence per outage, cleared by the next `hello_ok`; a connection test reproduces it
  with a refused upgrade).
* **Not measured: adopted / collected / quiesced / lost ticks.** No worker pod could start: a
  pod-mode server cannot publish the controller, canary or worker images (`archeto-server:v0.6.72`
  has no podman or skopeo: `podman exited 127`). Filed as **bd-yprynn** (P1); the adoption numbers
  move to that ticket's post-merge drill rerun. Other drill findings: **bd-ft7fsb** (the service-link
  `ARCHETO_PORT=tcp://...` collision) and **bd-xm2kvv** (the adoption-sweep `:enoent` crash on boot,
  `node add` needing a deployed release, no CA-bundle option in the node chart, NetworkPolicy egress to
  the API server). The first two drill-script defects (a `--check` that passed on a node that could not
  take work, a kill with no worker started) are fixed here.

## Budgets (formulas, with the measured numbers above)

Notation: `H` = heartbeat 10 s, `B` = agent reconnect lag after the server is Ready (backoff cap
`B_max` = 30 s configured, 25-28 s observed, plus `hello`), `R` = server restart time (the table),
`F` = `fence_after`, `G` = `restart_grace` = 180 s (fixed), `g` = pod `grace_s` = 120 s,
`S` = `snapshot_interval_s` = 300 s, `D` = shutdown drain = 5 s (`Archeto.Shutdown`). The agent's
silence is up to `H` (since the last ack) + `R` + `B`.

| Budget | Formula | With defaults and the measured `R` (B = 28 s) |
| --- | --- | --- |
| No fence on a **half-open socket** (force kill, node loss) | `R_force + B_max + H < F` | `34 + 28 + 10 = 72 s`: **does not fit F = 60**, fits F = 90 (18 s spare) |
| No fence on a **closed socket** (graceful delete, the normal case) | `R_graceful + B_max + H < G` | `13.6 + 28 + 10 = 52 s < 180 s`: fits with 128 s to spare, so `R_graceful` may grow to about 140 s |
| An outage that does fence | `R + B_max + H >= G` | outages >= ~140 s of server downtime: confirmed at 200 s (fence at 180 s) |
| No lost run state: the run is adopted (bd-671hxe) | the first two rows | |
| No lost *work* for a run that is quiesced (before bd-671hxe every run; now the ones not adopted) | the salvage upload must land: `R + B_max <= G + g - 15` and the upload accepted | `R + 28 <= 285 s`, else up to `S` = 300 s of work is lost (previous periodic checkpoint) |
| Pod grace vs final upload | snapshotter window `g - 15` must cover `R + B_max` after the fence | 105 s |

Recommendation:

* **`fence_after`**: it governs only the half-open-socket case (a graceful delete closes the socket
  and `restart_grace` governs). With the measured `R_force` the formula `ceil(R_force_p95 + B_max + H
  + 10)` gives **82 s**, so a force-killed or node-lost server fits only in the **90 s** cap
  (`nodes.fence_after_s`; `lost_after` then defaults to 120 s). Before adoption existed every
  restart quiesced every cluster run anyway, so a longer fence bought nothing. With adoption
  (bd-671hxe) a fenced run is collected instead of adopted, so set **90 s** for installs where
  the server pod can be force-killed. The default stays **60 s**.
  Do not raise it to cover restarts that close the socket cleanly, that is `restart_grace`'s job.
* **Server restart-time budget (SLO)**: `R_graceful_p95 <= G - B_max - H - margin` = **about
  120 s** (measured 12-14 s, so there is large headroom) and `R_force_p95 + B_max + H <= F`
  (72 s measured vs 60 s default). Size the chart's `startupProbe`, image pre-pull and cache root
  (a cold K8S-11 clone keeps `/readyz` at 503 `repos`) to hit it, and keep
  `terminationGracePeriodSeconds` (30) above the drain (`D` + `grace_ms` 25 s). A force kill adds
  the 30 s leader-lease TTL (`Leader`), which is most of the 20 s difference observed.
* **`restart_grace`** (180 s, not configurable): measured graceful `R + B + H` is 52 s, so it has
  headroom today; it must become a cluster-node setting if a cold cache or a slow image pull pushes
  `R_graceful_p95` toward 140 s (bd-zeyh6x).

## Code paths involved

* **Remote self-fence**: `Archeto.NodeAgent.Connection` (`heartbeat/1`, `lost/2`, `arm_restart_grace/1`,
  `handle_info(:restart_grace_fence)`), thresholds in `Archeto.Nodes.Liveness`,
  `Archeto.NodeAgent.Backend.K8s.fence_all/0`.
* **Adoption on boot**: `Archeto.Nodes.Recovery.await/1` -> `Archeto.Nodes.Adoption.attempt/3`
  (`Worker.Dispatch.adopt/2`), `Nodes.Session.hello_verdicts/2` / `adoptable/2`,
  `Boot.ReconcileSweep`, `Workers.Reconciler`; for a cluster node `Backend.K8s.adopt/1` ->
  `K8s.Controller.adopt/2` (bd-671hxe).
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
