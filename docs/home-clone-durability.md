# Home-clone durability (K8S-12)

Under `worker.placement: remote_only` every run happens on a node, and the server's
per-ticket **home clone** (a private clone, `Archeto.Worker.PrivateClone`) is the
only server-side copy of the work a node handed back but nobody has pushed yet: an
ingest (`Archeto.Nodes.Checkout.ingest/2`) lands the run's branch there and keeps its
uncommitted state at `refs/arbiter/checkpoint/<run>`. The clone lives on the cache
root, which a pod does not keep across a restart.

`Archeto.Nodes.HomeBundles` mirrors that work to the object store
([object-store.md](object-store.md)) as thin git bundles and rebuilds the clone from
them when it is gone. It never pushes a work-in-progress ref to the forge.

## When it is on

| Setting | Effect |
| --- | --- |
| `WARDMAST_HOME_BUNDLES=on` / `off` | forces mirroring (and the rebuild) on or off |
| unset (default) | on exactly when `WARDMAST_OBJECT_STORE=s3` |

A host install on the default `Local` store keeps its clones on its own disk and
writes nothing. `config :archeto, :home_bundles, enabled: true | false | :auto`
overrides the environment.

## What is written, and when

Under `bundles/<repo>/<ticket>/<run>/` (each segment URL-encoded, so `owner/name`
is one segment):

- `<sha256>.bundle`: a thin bundle of `refs/heads/<branch>` and the run's
  checkpoint ref. Its basis is what the forge already has (`origin/<base>`, and
  `origin/<branch>` once the branch is pushed and the tip descends from it), so it
  carries only the unpushed objects. No bundle is written when there is nothing
  the forge lacks.
- `manifest.json`: the refs and their shas, the basis, the bundle's key, digest and
  size, the event that wrote it, and when.

| Event | Trigger | Mode |
| --- | --- | --- |
| `ingest` | a node's checkout upload, after the quarantine passed | synchronous: the node gets its answer after the mirror |
| `checkpoint` | a seed that checkpointed uncommitted work on the primary | synchronous |
| `sync_back` | a Worker's sync-back (end of run, before a PR) | background task |
| `review_sync_back` | a ReviewGate's sync-back after its push, before a review | background task |

The bundle is written first, then the manifest (the commit point), then the run's
older bundle is deleted: a crash at any step leaves a manifest naming a bundle that
exists. Mirrors and rebuilds of one ticket are serialized. A failed mirror is
logged (`HomeBundles: could not mirror ...`) and never fails what triggered it; the
next one writes the whole state again.

Every mirror emits the `[:archeto, :home_bundles, :mirror]` telemetry event:
measurements `bundle_bytes` and `duration`, metadata `ticket`, `repo`, `run`,
`event` and `result`.

## Rebuild

A missing home clone is rebuilt from a fresh main repo, the forge and the newest
manifest of the ticket:

1. fetch `origin/<base>` and `origin/<branch>` into the main repo (best effort);
2. download the bundle, check its digest, `git bundle verify` it, fetch its branch;
3. take the newest of the mirrored tip, the main repo's branch and the forge's
   branch (a forge branch that diverged from the mirror wins, with a warning);
4. attach the private clone and re-apply the checkpoint when its parent is the tip,
   so the uncommitted work is back in the work tree.

A marker in the main repo's git dir flags a rebuild in progress; a half-built clone
is discarded and rebuilt on the next attempt.

Where it runs:

- **Boot**: the first step of `Archeto.Boot.ReconcileSweep`, after the repos are
  provisioned and before node recovery, the Reconciler and the resume gate opening.
  Every ticket that is not closed and has a manifest is rebuilt, four at a time,
  each bounded by 120 s, none started after 300 s. The log line is
  `HomeBundles: rebuilt N home clone(s) at boot: ...`; a failure is logged per
  ticket and retried lazily.
- **Resume**: `Dispatch.resume/2` (and `resume_session/2`, adoption) rebuilds a
  missing clone instead of refusing with `:no_outpost`. With nothing mirrored the
  answer is still `:no_outpost`; a mirror that cannot be rebuilt is
  `{:rehydrate_failed, reason}`, so the ticket is not dispatched fresh over work
  that exists in the store.
- **Node recovery**: `Archeto.Nodes.Recovery.context/1` rebuilds instead of
  answering `:no_home_clone`.

## Expiry

`Archeto.Nodes.HomeBundles.Expirer` runs hourly on the primary while mirroring is
on. It deletes a ticket's bundles once the ticket has been closed for the grace
period (`config :archeto, :home_bundles, grace_ms:`, default 7 days; a reopened
ticket keeps them), and those of a ticket that no longer exists. Turning mirroring
off stops the expiry too: clear `bundles/` yourself, or with a bucket lifecycle
rule, if you switch it off for good.

## Limits

- The store must not be on node-pinned storage (see
  [object-store.md](object-store.md)); a bundle there dies with the node.
- A bundle is one `PUT`, so S3's 5 GiB single-object limit applies.
- Only the branch and the checkpoint are mirrored. Ignored files in the clone (build
  output, dependency caches) are not, and are rebuilt by the next run.
- Each run of a ticket keeps its own newest bundle until the ticket expires; only
  the newest manifest across them is used for a rebuild.
