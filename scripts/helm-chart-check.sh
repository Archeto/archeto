#!/bin/sh
# CI's `helm-chart` job (bd-2u4lpp, docs/design/remote-workers.md §20.5): lint the
# archeto-node chart (and, from K8S-6 bd-2n3eur, the archeto server chart), render it for
# every mode and reach variant, and validate each
# render against the Kubernetes OpenAPI schemas with kubeconform. Needs `helm` and
# `kubeconform` on PATH; run it from anywhere:
#
#   scripts/helm-chart-check.sh
#
# KUBE_VERSION picks the schema set (the chart's kubeVersion floor is 1.30).
set -eu

chart="$(cd "$(dirname "$0")/.." && pwd)/charts/archeto-node"
kube_version="${KUBE_VERSION:-1.31.0}"
ns=wardmast-workers
direct="--set primary.url=https://arbiter.example.test --set networkPolicy.controllerEgress.primaryCIDRs={100.64.0.10/32,100.64.0.11/32}"

command -v helm >/dev/null || { echo "helm-chart-check: helm not on PATH" >&2; exit 2; }
command -v kubeconform >/dev/null || { echo "helm-chart-check: kubeconform not on PATH" >&2; exit 2; }

echo "== helm lint --strict"
# shellcheck disable=SC2086 # $direct is a list of --set arguments
helm lint --strict "$chart" $direct

# name | helm arguments
check() {
  name="$1"
  shift
  echo "== $name"
  # shellcheck disable=SC2068 # the arguments are already split
  helm template my-cluster "$chart" --namespace "$ns" $@ |
    kubeconform -strict -summary -kubernetes-version "$kube_version" -
}

check "mode all, reach direct" $direct
check "mode bootstrap" $direct --set mode=bootstrap
check "mode node" $direct --set mode=node
check "reach tailscale" --set primary.url=https://arbiter.example.test --set reach.mode=tailscale
check "reach proxy" --set primary.url=https://arbiter.example.test --set reach.mode=proxy \
  --set reach.proxy.url=http://proxy.example.test:3128 --set 'reach.proxy.cidrs={10.9.0.5/32}'
check "admission policy" $direct --set admissionPolicy.enabled=true \
  --set 'registries[0].prefix=registry.example.test/arbiter' --set 'registries[0].pullSecret=wardmast-registry'
check "controller priority class override" $direct --set controller.priorityClassName=arbiter-ctl \
  --set controller.priorityClass.value=5000 --set controller.priorityClass.preemptionPolicy=Never
check "controller priority class not created, none named" $direct \
  --set controller.priorityClass.create=false --set controller.priorityClassName=
check "runtime class, placement, join token"$direct --set runtimeClass.create=true \
  --set placement.runtimeClassName=gvisor --set runtimeClass.handler=runsc \
  --set 'placement.tolerations[0].key=dedicated' --set 'placement.tolerations[0].operator=Exists' \
  --set placement.nodeSelector.pool=ci --set join.token=abc123

# A chart that accepts a typo, a missing primary or a catch-all CIDR would install a node
# with a silent default. Each of these must be refused.
refuse() {
  name="$1"
  shift
  echo "== refused: $name"
  # shellcheck disable=SC2068
  if helm template my-cluster "$chart" --namespace "$ns" $@ >/dev/null 2>&1; then
    echo "helm-chart-check: expected '$name' to be refused" >&2
    exit 1
  fi
}

refuse "controller class not above the workers'" $direct --set controller.priorityClass.value=-100
refuse "controller class policy outside PreemptLowerPriority|Never" $direct \
  --set controller.priorityClass.preemptionPolicy=Sometimes
refuse "unknown top-level key"$direct --set concurency.max=3
refuse "unknown nested key" $direct --set workers.requests.gpu=1
refuse "mode outside all|bootstrap|node" $direct --set mode=everything
refuse "no primary url" --set 'networkPolicy.controllerEgress.primaryCIDRs={1.2.3.4/32}'
refuse "direct without primaryCIDRs" --set primary.url=https://arbiter.example.test
refuse "catch-all primary CIDR" --set primary.url=https://arbiter.example.test \
  --set 'networkPolicy.controllerEgress.primaryCIDRs={0.0.0.0/0}'
refuse "proxy without cidrs" --set primary.url=https://arbiter.example.test --set reach.mode=proxy \
  --set reach.proxy.url=http://proxy.example.test:3128
refuse "admission policy without registries" $direct --set admissionPolicy.enabled=true
refuse "tailscale tag without the tag: prefix" --set primary.url=https://arbiter.example.test \
  --set reach.mode=tailscale --set reach.tailscale.tag=arbiter-node

# ---- charts/archeto (the server, K8S-6 bd-2n3eur) --------------------------------------------
server="$(cd "$(dirname "$0")/.." && pwd)/charts/archeto"

for v in postgres-uri postgres-parts sqlite tailscale ingress; do
  echo "== archeto lint --strict ($v)"
  helm lint --strict "$server" -f "$server/ci/$v-values.yaml"
done

server_check() {
  name="$1"
  values="$2"
  echo "== archeto: $name"
  helm template archeto "$server" --namespace archeto -f "$server/ci/$values-values.yaml" |
    kubeconform -strict -summary -kubernetes-version "$kube_version" -
}

server_check "postgres by URI" postgres-uri
server_check "postgres by parts" postgres-parts
server_check "sqlite" sqlite
server_check "tailscale sidecar" tailscale
server_check "ingress" ingress

# No secret value in a render, a Secret holding data, or a PersistentVolumeClaim by default.
echo "== archeto: secrets only by reference, no PVC in the default render"
for v in postgres-uri postgres-parts tailscale ingress; do
  out="$(helm template archeto "$server" --namespace archeto -f "$server/ci/$v-values.yaml")"
  if printf "%s\n" "$out" | grep -E "^kind: PersistentVolumeClaim$" >/dev/null; then
    echo "helm-chart-check: archeto $v renders a PersistentVolumeClaim by default" >&2
    exit 1
  fi
  # Every Secret object must be empty (only the tailscale state Secret exists).
  if printf "%s\n" "$out" | awk "BEGIN{RS=\"---\\n\"} /kind: Secret/ && (/\ndata:/ || /\nstringData:/) {bad=1} END{exit bad?0:1}"; then
    echo "helm-chart-check: archeto $v renders a Secret holding data" >&2
    exit 1
  fi
done

server_refuse() {
  name="$1"
  shift
  echo "== archeto refused: $name"
  # shellcheck disable=SC2068
  if helm template archeto "$server" --namespace archeto -f "$server/ci/postgres-uri-values.yaml" $@ >/dev/null 2>&1; then
    echo "helm-chart-check: expected archeto '$name' to be refused" >&2
    exit 1
  fi
}

server_refuse "two replicas" --set replicas=2
server_refuse "unknown key" --set databse.type=postgres
server_refuse "database type outside postgres|sqlite" --set database.type=mysql
server_refuse "uri and parts together" --set database.postgres.host=pg
server_refuse "no cloak key" --set secrets.cloakKey.existingSecret=
server_refuse "no SECRET_KEY_BASE" --set secrets.secretKeyBase.existingSecret=
server_refuse "no install id" --set installId.value=
server_refuse "priority class not above CI" --set priorityClass.value=0
server_refuse "local object store on an emptyDir" --set objectStore.type=local
server_refuse "rolling update on sqlite" --set database.type=sqlite --set database.postgres.uri.existingSecret= --set strategy.type=RollingUpdate
server_refuse "tailscale without an auth key Secret" --set tailscale.enabled=true

echo "helm-chart-check: ok"
