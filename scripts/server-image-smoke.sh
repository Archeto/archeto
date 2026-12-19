#!/bin/sh
# bd-a8ha4n (K8S-5): prove the Archeto server image is what the docs say it is,
# then boot it against a throwaway Postgres and wait for /readyz.
#
# Usage: scripts/server-image-smoke.sh <image> [docker|podman] [timeout-seconds]
#
# 1. Contents: non-root user, tini as PID 1's entrypoint, git/ssh/tmux, `claude
#    --version` works, `codex` and `agy` absent, the role/data-home defaults.
# 2. Boot: a postgres:17 container on a private network, Archeto.Release.migrate, then
#    a fresh server container; GET /readyz must return 200 within the
#    timeout (default 120s). The container is removed by the name this script
#    gave it, never by pattern.
set -eu

image="${1:?usage: server-image-smoke.sh <image> [docker|podman] [timeout-seconds]}"
engine="${2:-docker}"
timeout_s="${3:-120}"
name="archeto-server-smoke-$$"

fail() { echo "server-image-smoke: $*" >&2; exit 1; }

# -- 1. contents ---------------------------------------------------------------------
"$engine" run --rm --entrypoint /bin/sh "$image" -ec '
  [ "$(id -u)" != "0" ] || { echo "image runs as root" >&2; exit 1; }
  claude --version
  git --version
  ssh -V
  tmux -V
  for cli in codex agy podman skopeo buildah; do
    if command -v "$cli" >/dev/null 2>&1; then echo "$cli is in the image" >&2; exit 1; fi
  done
  [ "$WARDMAST_ROLE" = "primary" ] || { echo "WARDMAST_ROLE=$WARDMAST_ROLE" >&2; exit 1; }
  [ -n "$WARDMAST_DATA_HOME" ] && [ -w "$WARDMAST_DATA_HOME" ] || { echo "data home not writable" >&2; exit 1; }
  echo "contents ok"
' || fail "image contents check failed"

entrypoint="$("$engine" image inspect "$image" --format '{{json .Config.Entrypoint}}')"
case "$entrypoint" in
  *tini*) ;;
  *) fail "entrypoint is not tini: $entrypoint" ;;
esac

# -- 2. boot against a throwaway Postgres + /readyz ----------------------------------
# The server image is the Postgres-flavour release (k8s is Postgres only), so the
# boot needs a database: a postgres:17 container on a private network, both named by
# this script and removed by name on exit, never by pattern.
pg_image="${SMOKE_POSTGRES_IMAGE:-docker.io/library/postgres:17}"
net="$name-net"
pg="$name-pg"
cleanup() {
  "$engine" rm -f "$name" "$pg" >/dev/null 2>&1 || true
  "$engine" network rm "$net" >/dev/null 2>&1 || true
}
trap cleanup EXIT

secret() { head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n'; }
cloak="$(head -c 32 /dev/urandom | base64)"
pgpass="$(secret)"

"$engine" network create "$net" >/dev/null || fail "could not create the network"
"$engine" run -d --name "$pg" --network "$net" -e POSTGRES_PASSWORD="$pgpass" "$pg_image" >/dev/null \
  || fail "could not start postgres"

pg_deadline=$(( $(date +%s) + 60 ))
until "$engine" exec "$pg" pg_isready -U postgres >/dev/null 2>&1; do
  [ "$(date +%s)" -lt "$pg_deadline" ] || fail "postgres not ready within 60s"
  sleep 1
done

# No volume: /data is the image's own (empty, user-owned) directory. Publish to an
# ephemeral loopback port.
set -- -e DATABASE_URL="postgres://postgres:${pgpass}@${pg}:5432/postgres" \
  -e SECRET_KEY_BASE="$(secret)$(secret)" \
  -e WARDMAST_CLOAK_KEY="$cloak"

# Apply the Postgres baseline migrations, as the release smoke does.
"$engine" run --rm --network "$net" "$@" "$image" /opt/archeto/bin/archeto eval 'Archeto.Release.migrate()' \
  || fail "Archeto.Release.migrate() failed"

"$engine" run -d --name "$name" --network "$net" -p 127.0.0.1::4848 "$@" "$image" >/dev/null \
  || fail "could not start the container"

port="$("$engine" port "$name" 4848/tcp | head -n1 | sed 's/.*://')"
[ -n "$port" ] || fail "no published port"

deadline=$(( $(date +%s) + timeout_s ))
while :; do
  code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${port}/readyz" || true)"
  if [ "$code" = "200" ]; then
    echo "readyz: 200"
    curl -fsS "http://127.0.0.1:${port}/readyz"; echo
    break
  fi
  if [ "$("$engine" inspect -f '{{.State.Running}}' "$name")" != "true" ]; then
    "$engine" logs "$name" >&2 || true
    fail "container exited before /readyz was ready"
  fi
  if [ "$(date +%s)" -ge "$deadline" ]; then
    "$engine" logs "$name" >&2 || true
    fail "/readyz not 200 within ${timeout_s}s (last status: ${code:-none})"
  fi
  sleep 2
done

# A Postgres-flavour release never opens a SQLite file.
if "$engine" exec "$name" sh -c 'ls "$WARDMAST_DATA_HOME"/*.sqlite3' >/dev/null 2>&1; then
  fail "the server image created a SQLite database"
fi
echo "server image smoke ok"
