# Pod mode: where a cluster node's images come from

A server running in a pod (`charts/archeto`, `ARCHETO_POD_MODE=1`, [server-image.md](server-image.md))
has **no image builder**: the `archeto-server` image carries no podman, skopeo or buildah, runs as
uid 10001 and adds no setuid binary. The classic primary builds and pushes its images with podman
(`Archeto.Worker.Image.Publisher`). In a pod that failed with `podman exited 127: podman: not found`
at the first step, the node's network canary then had no image
(`readiness: not proven: the canary could not complete ({:no_image, :not_published})`) and
dispatch was `held: no node has capacity` (bd-yprynn, found by the K8S-15 drill).

## Design: name the release's own images by digest, do not build

A pod-mode server **is** a release, and release CI (`publish-oci`) already published that release's
images to GHCR. So in pod mode the server builds nothing. At boot (and on demand) it asks the
registry for the digest of

| Image | Repository (default) | Tag | Used for |
| --- | --- | --- | --- |
| controller | `ghcr.io/archeto/archeto-controller` | the server version, e.g. `0.6.72` | the node controller, upgrades, and the **canary** (it only needs `sh`) |
| worker base | `ghcr.io/archeto/archeto-worker-base` | the server version (release CI adds this tag next to the content-hash one) | the shared toolchain base every run image is built on |

with a plain `HEAD /v2/<name>/manifests/<tag>` over HTTPS (`Registry.manifest_digest/4`: an anonymous
bearer token where the registry wants one, as GHCR does). The answer is a digest-pinned reference
(`ghcr.io/archeto/archeto-controller@sha256:...`) in the shape the publisher returns for a build, so
`GET /nodes/cluster` hands the controller its `canary_image` and the pod builder pins everything by
digest as before. No binary is involved: `Archeto.Worker.Image.PodImages`.

Why this one of the three options in the ticket:

* **(a) skopeo in the server image** copies by digest, but then the pod would hold registry write
  credentials and copy the images into a second registry, for images that are already public and
  (optionally) signed at their source. It also adds a binary to a hardened image for a copy a
  node can do itself by pulling.
* **(c) rootless buildah in the pod** needs `newuidmap`/`newgidmap` (setuid) or user namespaces, which
  clashes with the restricted PodSecurity profile the chart ships under.
* **(b)** needs no new binary, no write credential and no storage, keeps the image non-root with no
  added setuid binary, and uses artifacts whose provenance (cosign, the release's own build) is
  already established.

Boundary mode rewrites both default repositories to the internal mirror
(`Archeto.BoundaryMode.resolve_managed_image/1`); to point elsewhere set
`config :archeto, Archeto.Worker.Image.PodImages, controller_repository: "...", worker_repository: "..."`
and mirror the same tags there.

## What the operator sets up

1. `nodes.registry` is set (a node pulls under that prefix; the controller refuses to boot without it).
2. The node's `registries` (chart value `registries[]`, KH13) includes the release prefix, because the
   pod builder only admits digest-pinned images under a configured prefix:

   ```yaml
   registries:
     - prefix: ghcr.io/archeto/   # public images: no pullSecret
   ```
3. The server pod can reach the registry (egress on 443 to `ghcr.io`, or to your mirror).

`arb doctor` shows a `pod mode: node images` row: both images by digest when resolved; otherwise
which one is missing and the publisher's last error (a development build has no release images:
`{:image_not_published, "ghcr.io/archeto/archeto-controller:<version>"}`; an unreachable registry is
`{:registry_unreachable, host, reason}`).

## What a pod cannot do: run images and a repo's own image

A run image is the worker base **plus the provider CLI layers** (`claude`, `arb`, ...) and, for a repo,
a toolchain layer and a deps seed. Those are `podman build`s. In pod mode:

* `Publisher.ensure_ready/2` answers `{:error, {:pod_mode_no_builder, detail}}` immediately, never a
  podman exit code, and the card is **held** with the reason `this server runs in a pod and has no
  image builder`. `worker.placement: remote_only` (the pod-mode default) keeps it off the pod.
* A repo's own image (`image.source: containerfile`, a committed `.arbiter/Containerfile` that `auto`
  would take, or `prebuilt`, whose CLI overlay is also a build) is refused with `repo_custom?: true`
  **at planning** (`Image.plan/3`), before `skopeo inspect` or a base-pin lookup could run, so the
  error is never `podman exited 127`: the message says the repo's own image cannot be built or
  overlaid in a pod. Use `image.source: generated` on a primary with a builder, or
  `worker.placement: local_only`.
* Resolving a base-image pin (`Pins.resolve_remote/2`) is refused the same way (`needs: :base_pin`).

`arb doctor` shows the error of each image separately: a failure on the controller is not hidden
when the worker base resolves later.

So after this change a pod-mode server **proves a node's network policy and readiness** (the canary
and controller images exist), but a run image that carries the provider CLIs still needs a builder.
**Known limit.** A runnable cluster worker image is the worker base plus a per-repo toolchain, a deps
seed and the provider CLIs, including the proprietary `claude` binary. Release CI cannot publish
that: its GHCR packages are public, and the publisher itself refuses any public registry for an
image carrying `claude` (`Registry` moduledoc, `public_ok`). So a pod-mode server still cannot
*produce* a run image; that needs a builder somewhere (a primary with podman publishing to
`nodes.registry`, which the pod's node then pulls) or a daemonless layer composer, tracked as a
follow-up outside this change.
