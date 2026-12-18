# Moving a cluster node from the Wardmast chart to the Archeto chart

R6 of the rename (`docs/rename/archeto.md`, phase 4 step 7). A cluster node installed
from the `wardmast-node` chart (`oci://ghcr.io/wardmast/charts/wardmast-node`, controller
image `ghcr.io/wardmast/wardmast-controller`) moves to the `archeto-node` chart
(`oci://ghcr.io/archeto/charts/archeto-node`, image `ghcr.io/archeto/archeto-controller`).

**It is one in-place `helm upgrade` of the same release.** The Archeto chart renders the
same objects under the same names as the Wardmast chart, so Helm sees an ordinary upgrade:
nothing is deleted, no Secret is copied, no Deployment is replaced. The namespace
(`arbiter-workers` on mesaana) and the Tailscale tag `tag:arbiter-node` do not change.

This is the procedure that moved mesaana (release `mesaana`, namespace `arbiter-workers`)
from `wardmast-node` 0.6.68 to `archeto-node` 0.6.69 on 2026-12-18 (Helm revision 122 to
123). The controller reconnected and `doctor` was all ok.

## Why nothing is renamed

The chart's object names are fixed and they stay `wardmast-*` (`docs/rename/archeto.md`
section 3 and "What R4 did"): the Role's `resourceNames`, the NetworkPolicy selectors, the
admission policy and the controller's own Lease/Service/Secret lookups all hard-code them.
Only the chart name (`Chart.yaml`), the chart/image locations and the `helm.sh/chart`
label change. The label `app.kubernetes.io/part-of: wardmast` and the Deployment selector
`app.kubernetes.io/name: wardmast-controller` are unchanged, so everything the old release
labelled stays readable and selectable.

The objects of a `mode=all` release (no `--set-file join.token`), identical in both charts:

| Kind | Name |
|---|---|
| `PriorityClass` | `wardmast-controller`, `wardmast-worker` |
| `ResourceQuota` | `wardmast-workers` |
| `LimitRange` | `wardmast-workers` |
| `NetworkPolicy` | `default-deny`, `worker-to-controller`, `controller-ingress-from-workers`, `controller-egress` |
| `ServiceAccount` | `wardmast-controller`, `wardmast-worker` |
| `Role`, `RoleBinding` | `wardmast-controller` |
| `Secret` | `wardmast-node-credential`, `wardmast-controller-ca` (empty in the chart; the controller writes the credential and CA key) |
| `ConfigMap` | `wardmast-controller-config`, `wardmast-ca` |
| `Lease` | `wardmast-controller` |
| `Service` | `wardmast-controller` |
| `Deployment` | `wardmast-controller` |

The Namespace is not a chart object. The join Secret (`wardmast-join` by default) is created
by hand, outside the release.

## Before you start

1. **Upgrade the primary first.** The node agent speaks to the primary with either node
   credential header (`x-arbiter-node-credential` or `x-archeto-node-credential`, R1), so
   a primary on the R1+ release accepts the node before and after the move. Deploy the
   primary release, then move the node. Do not move a node ahead of its primary.
2. **Note the current state** so you can roll back:

   ```sh
   helm -n arbiter-workers list                    # release name, chart, revision
   helm -n arbiter-workers history mesaana         # note the current revision (122 here)
   helm -n arbiter-workers get values mesaana      # `image.repository` is the OLD one
   arb node show mesaana                           # state: online
   ```

3. **Pick the version.** Use the release the primary runs (chart `version` and `appVersion`
   are both stamped with the release tag, so chart and image never skew).
4. **Quiet window.** The Deployment strategy is `Recreate`, so the controller pod is
   replaced and the node is offline for the length of one restart. Running worker pods
   are not touched by the upgrade; drain first (`arb node drain mesaana`) if you want none
   in flight.

## Dry run: `helm template`

Render the new chart with the release's own values and compare the `(kind, name)` set with
what is installed. They must be the same set (the 19 of the table below, plus any optional ones your values enable; mesaana had 20):

```sh
helm -n arbiter-workers get values mesaana -o yaml > "$TMPDIR/mesaana-values.yaml"

helm template mesaana oci://ghcr.io/archeto/charts/archeto-node --version 0.6.69 \
  -n arbiter-workers -f "$TMPDIR/mesaana-values.yaml" \
  --set image.repository=ghcr.io/archeto/archeto-controller --set image.tag=v0.6.69 \
  | grep -E '^(kind|  name):' | paste - - | sort > "$TMPDIR/new.txt"

helm -n arbiter-workers get manifest mesaana \
  | grep -E '^(kind|  name):' | paste - - | sort > "$TMPDIR/old.txt"

diff "$TMPDIR/old.txt" "$TMPDIR/new.txt" && echo "same objects: upgrade in place"
```

An empty diff means the upgrade is in place. A non-empty diff means this install is
not the stock chart (a fork, an older chart, or a renamed object): stop and use
"If the objects differ" below.

## The upgrade

```sh
helm upgrade mesaana oci://ghcr.io/archeto/charts/archeto-node --version 0.6.69 \
  -n arbiter-workers --reset-then-reuse-values \
  --set image.repository=ghcr.io/archeto/archeto-controller \
  --set image.tag=v0.6.69 \
  --wait
```

- Keep the **release name** (`mesaana`): it is the node name the primary knows
  (`ARB_NODE_NAME` and `ARB_HELM_RELEASE` come from it). A new release name is a new node.
- `--reset-then-reuse-values` takes the new chart's defaults and re-applies your old
  values on top. It keeps the **old** `image.repository` from the release, so set
  `image.repository` explicitly as above; otherwise the node stays on the Wardmast image
  while the chart moves. `image.tag` is set for the same reason (it defaults to the
  chart's `appVersion`, but be explicit).
- `chartRef` defaults to the Archeto chart, so the controller's own upgrade hint now names
  the new location. If you pinned `chartRef` in your values, update it.

## Verify

```sh
kubectl -n arbiter-workers rollout status deploy/wardmast-controller
kubectl -n arbiter-workers logs deploy/wardmast-controller | tail -30   # joined, no auth error
kubectl -n arbiter-workers get deploy wardmast-controller \
  -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'        # ghcr.io/archeto/archeto-controller:v0.6.69
kubectl -n arbiter-workers get lease,svc,secret | grep wardmast        # the objects of the table above
arb node show mesaana                                                  # online, controller version v0.6.69
archeto doctor                                                         # all ok
```

Then dispatch one small task to the node and confirm a worker pod starts and finishes
(`kubectl -n arbiter-workers get pods -w`). Note: the Deployment is still named
`wardmast-controller`; that is expected.

## Rollback

Helm keeps the previous revision, and nothing in the cluster was deleted or rewritten, so
rollback is a Helm rollback to the revision noted above:

```sh
helm rollback mesaana 122 -n arbiter-workers --wait
```

This restores the Wardmast chart's manifests and the Wardmast controller image. The node
credential Secret was never touched, so the node rejoins with its existing credential. The
primary keeps accepting the node under either header, so a rolled-back node works against
the same primary. Verify with the same commands as above (the image is now
`ghcr.io/wardmast/wardmast-controller`). The old chart and image remain published for the
shim window (`docs/rename/archeto.md`, R8 retires them).

## If the objects differ

The in-place path relies on the `helm template` diff being empty. If it is not (for
example a release installed from a fork that already renamed objects), Helm cannot adopt
the old objects, and the Deployment selector is immutable, so `helm upgrade` fails with
`field is immutable`. Then, in a quiet window with the node drained:

1. Copy the credential Secrets the controller wrote, with Helm ownership metadata for the
   *new* release, so the new release adopts them instead of failing with "exists and
   cannot be imported":

   ```sh
   kubectl -n arbiter-workers get secret wardmast-node-credential -o yaml \
     > "$TMPDIR/cred.yaml"      # then strip resourceVersion, uid and creationTimestamp by hand
   # add: labels app.kubernetes.io/managed-by=Helm
   #      annotations meta.helm.sh/release-name=<release>, meta.helm.sh/release-namespace=arbiter-workers
   ```

   Do the same for `wardmast-controller-ca`. Without them a new release starts with empty
   Secrets and the node has to re-join with a fresh token.
2. Delete the old Deployment (`kubectl -n arbiter-workers delete deploy wardmast-controller`)
   because its selector cannot be changed.
3. `helm install`/`helm upgrade` the Archeto chart as above, then verify. Check that
   the Lease (`wardmast-controller`) and Service (`wardmast-controller`) exist and the
   Service has an endpoint (`kubectl get endpoints wardmast-controller`).

Rollback for this path is `helm uninstall` of the new release (it removes the Secrets, so
keep the copies from step 1), re-applying the old release's manifest from
`helm get manifest` saved before you started, and restoring the Secrets.

## Renaming an object later

Nothing in this runbook renames an object, and that is deliberate. Renaming an object
(for example `wardmast-controller` to `archeto-controller`) is a different migration and
needs, before any chart change:

- The controller and the node agent to read both names (the Role `resourceNames`, the
  Lease, the Service, the credential Secret lookup in `Archeto.NodeAgent.K8s.Credential`),
  as R1 did for headers and labels.
- The Deployment selector, which is immutable: the Deployment must be deleted and
  recreated (this runbook's "If the objects differ", step 2).
- The credential and CA Secrets copied across with Helm ownership metadata (step 1 there),
  since the controller writes them and the chart ships them empty.
- The NetworkPolicies, the admission policy (`wardmast-worker-pods`) and the worker
  ServiceAccount (`wardmast-worker`) to change in lock-step with the pods they select.
- `HelmChartMigrationTest` (frozen object set) to be updated in the same PR.

The namespace `arbiter-workers` is not renamable and the chart must not hard-code it.
`tag:arbiter-node` lives in the tailnet ACL and stays.
