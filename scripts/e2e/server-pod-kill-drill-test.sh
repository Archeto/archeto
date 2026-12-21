#!/usr/bin/env bash
# Self-test for scripts/e2e/server-pod-kill-drill.sh (bd-7tjl2e, K8S-15) with FAKE kubectl, helm
# and arb binaries: no cluster is needed. It checks the argument handling, the --dry-run plan, the
# --check preflight, and a whole scripted drill against a fake cluster whose answers change when the
# server pod is "deleted": one run whose pod survives (adopted), one whose pod is replaced (collected
# and resumed, with 3 ticks of marker lost), and one whose pod is gone for good (quiesced, never
# resumed). The real drill is run by the coordinator on k3d; this proves the harness logic only.
set -eu

here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
drill="$here/server-pod-kill-drill.sh"
t=$(mktemp -d "${TMPDIR:-/tmp}/kill-drill-test.XXXXXX")
trap 'rm -rf "$t"' EXIT
mkdir -p "$t/bin" "$t/state"

fail() { echo "FAIL: $1" >&2; exit 1; }
has() { grep -q -- "$2" "$1" || { echo "--- $1:" >&2; cat "$1" >&2; fail "expected '$2' in $1"; }; }
hasnt() { if grep -q -- "$2" "$1"; then fail "did not expect '$2' in $1"; fi; }

# -- fakes --------------------------------------------------------------------------------------
cat >"$t/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
# Records every call; answers from $FAKE_STATE. `--context X` is dropped first.
echo "kubectl $*" >>"$FAKE_STATE/calls"
[ "${1:-}" = "--context" ] && shift 2
args="$*"
killed() { [ -f "$FAKE_STATE/killed" ]; }
bump() { n=$(cat "$FAKE_STATE/$1" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" >"$FAKE_STATE/$1"; echo "$n"; }
case "$args" in
  "config get-contexts -o name") echo "${FAKE_CONTEXT:-k3d-drill}" ;;
  *"get deploy "* | *"get deployment "*)
    [ -z "${FAKE_NO_SERVER:-}" ] || { echo "Error from server (NotFound)" >&2; exit 1; }
    echo "deployment.apps/x" ;;
  *"get --raw"*readyz*)
    if killed; then [ "$(bump ready.n)" -ge 3 ] || exit 1; fi
    echo ok ;;
  *"get pods"*"app.kubernetes.io/instance"*)
    if killed; then
      if [ "$(bump srv.n)" -le 2 ]; then echo "uid-old terminating False"; else echo "uid-new live True"; fi
    else echo "uid-old live True"; fi ;;
  *"get pods"*"app.kubernetes.io/name=wardmast-worker"*)
    [ -z "${FAKE_NO_WORKERS:-}" ] || exit 0
    if killed; then
      echo "podA uidA Running - bd-1 run1 node1"
      echo "podC uidC Running - bd-2 run3 node1"
    else
      echo "podA uidA Running - bd-1 run1 node1"
      echo "podB uidB Running - bd-2 run2 node1"
      echo "podD uidD Running - bd-3 run4 node2"
    fi ;;
  *"delete pod"*) touch "$FAKE_STATE/killed" ;;
  # podC restored to checkpoint tick 9 (pre-kill 12), then its loop carried on: the file never
  # shows a rewind (1..16); only the first tail after the restore says 9.
  *"exec"*"podC"*"cat "*) seq 1 16 ;;
  *"exec"*"podA"*"cat "*) seq 1 20 ;;
  *"exec"*"podA"*) if killed; then echo 20; else echo 12; fi ;;
  *"exec"*"podB"*) echo 12 ;;
  *"exec"*"podC"*) if [ "$(bump podC.tail)" = 1 ]; then echo 9; else echo 16; fi ;;
  *"exec"*"podD"*) echo 7 ;;
  *"logs"*"wardmast-controller"*"--previous"*)
    echo "node agent fenced run run3 (previous container)" ;;
  *"logs"*"wardmast-controller"*)
    echo "node agent disconnected (closed); retrying in 1000 ms"
    echo "node agent: primary does not know run run2; quiescing it" ;;
  *"logs"*)
    echo "Nodes.Recovery: run run1 (bd-1) adopted by a new Worker"
    echo "[error] Archeto.Sessions adoption sweep crashed: :enoent"
    echo "adopt is mentioned here but this is not an adoption" ;;
  *) ;;
esac
exit 0
FAKE
cat >"$t/bin/arb" <<'FAKE'
#!/usr/bin/env bash
echo "arb $*" >>"$FAKE_STATE/calls"
default='{"name":"drill","state":"online","health":"ready","degraded":[],"pull_blocked":[],"images":{"worker":"registry.test/worker@sha256:abc"},"max":2}'
if [ "${1:-}" = node ] && [ "${2:-}" = show ]; then printf '%s\n' "${FAKE_NODE_JSON:-$default}"; fi
exit 0
FAKE
cat >"$t/bin/helm" <<'FAKE'
#!/usr/bin/env bash
echo "helm $*" >>"$FAKE_STATE/calls"
echo "NAME  NAMESPACE  REVISION  STATUS  CHART  APP VERSION"
FAKE
chmod +x "$t/bin/"*

export FAKE_STATE="$t/state"
base_path="$t/bin:/usr/bin:/bin"
common=(--context k3d-drill --node drill --tickets "bd-1,bd-2,bd-3" --adopt-observe-s 0 --warmup-s 0)

# -- 1. argument handling -----------------------------------------------------------------------
rc=0
PATH="/usr/bin:/bin" bash "$drill" --bogus >"$t/o1" 2>&1 || rc=$?
[ "$rc" = 2 ] || fail "unknown option should exit 2, got $rc"
has "$t/o1" "unknown option"

rc=0
PATH="/usr/bin:/bin" bash "$drill" --dry-run --out-dir "$t/o" >"$t/o2" 2>&1 || rc=$?
[ "$rc" = 2 ] || fail "missing --tickets should exit 2, got $rc"
has "$t/o2" "--tickets"

rc=0
PATH="/usr/bin:/bin" bash "$drill" --dry-run --tickets bd-1 --kill sideways --out-dir "$t/o" >"$t/o3" 2>&1 || rc=$?
[ "$rc" = 2 ] || fail "bad --kill should exit 2, got $rc"

# -- 2. --dry-run: no kubectl on PATH at all, a plan and a JSON skeleton ------------------------
rm -rf "$t/dry"
PATH="/usr/bin:/bin" bash "$drill" --dry-run "${common[@]}" --kill force --outage-s 200 --out-dir "$t/dry" >"$t/o4" 2>&1 ||
  { cat "$t/o4" >&2; fail "--dry-run failed"; }
has "$t/o4" "PLAN"
has "$t/o4" "kubectl --context k3d-drill"
has "$t/o4" "helm --kube-context k3d-drill"
has "$t/o4" "arb dispatch bd-1"
has "$t/o4" "delete pod"
has "$t/o4" "--grace-period=0 --force"
has "$t/o4" "scale deployment"
has "$t/o4" "/readyz"
has "$t/dry/results.json" '"mode": "dry-run"'
has "$t/dry/results.json" '"kill": "force"'
has "$t/dry/results.json" '"outage_s": 200'
[ -s "$t/dry/summary.txt" ] || fail "dry-run wrote no summary"
[ ! -f "$t/state/calls" ] || fail "dry-run must not call kubectl/helm/arb"

# -- 3. --check: preflight against the fakes ----------------------------------------------------
PATH="$base_path" bash "$drill" --check "${common[@]}" --out-dir "$t/chk" >"$t/o5" 2>&1 || { cat "$t/o5" >&2; fail "--check failed"; }
has "$t/o5" "check ok"
hasnt "$t/state/calls" "delete pod"
hasnt "$t/state/calls" "arb dispatch"

rc=0
FAKE_CONTEXT=prod-eu PATH="$base_path" bash "$drill" --check --context prod-eu --tickets bd-1 --out-dir "$t/chk2" >"$t/o6" 2>&1 || rc=$?
[ "$rc" = 2 ] || fail "a non k3d-/kind- context must be refused (exit 2), got $rc"
has "$t/o6" "k3d-"

rc=0
FAKE_NO_SERVER=1 PATH="$base_path" bash "$drill" --check "${common[@]}" --out-dir "$t/chk3" >"$t/o7" 2>&1 || rc=$?
[ "$rc" = 2 ] || fail "--check without a server deployment should exit 2, got $rc"

# -- 4. a whole drill against the fake cluster --------------------------------------------------
rm -f "$t/state/calls" "$t/state/killed" "$t/state/ready.n" "$t/state/srv.n"
DRILL_SLEEP_CMD=true PATH="$base_path" bash "$drill" "${common[@]}" --settle-timeout-s 5 --out-dir "$t/run" >"$t/o8" 2>&1 ||
  { cat "$t/o8" >&2; fail "the drill failed"; }
r="$t/run/results.json"
has "$r" '"mode": "run"'
has "$r" '"kill": "graceful"'
has "$r" '"restart_time_s": [0-9]'
has "$r" '"runs_total": 3'
has "$r" '"adopted": 1'
has "$r" '"collected_resumed": 1'
has "$r" '"quiesced_not_resumed": 1'
has "$r" '"ticket": "bd-1"'
has "$r" '"classification": "adopted"'
has "$r" '"classification": "collected_resumed"'
has "$r" '"classification": "quiesced_not_resumed"'
has "$r" '"marker_before": 12'
has "$r" '"marker_after": 16'
has "$r" '"lost_ticks": 3'
has "$r" '"controller_fenced_lines": 1'
has "$r" '"work_lost": true'
has "$r" '"work_lost": "unknown"'
has "$r" '"work_lost": false'
has "$r" '"any_work_lost": true'
has "$r" '"controller_log"'
has "$t/run/summary.txt" "restart"
has "$t/run/summary.txt" "bd-2"
has "$t/state/calls" "arb dispatch bd-1"
has "$t/state/calls" "delete pod"

# --fail-on-loss turns a measured loss into exit 10.
rm -f "$t/state/killed" "$t/state/ready.n" "$t/state/srv.n" "$t/state/podC.tail"
rc=0
DRILL_SLEEP_CMD=true PATH="$base_path" bash "$drill" "${common[@]}" --settle-timeout-s 5 --fail-on-loss --out-dir "$t/run2" >"$t/o9" 2>&1 || rc=$?
[ "$rc" = 10 ] || fail "--fail-on-loss should exit 10 on a loss, got $rc"


# The adopt count matches the real adoption line only; a crash line is counted on its own.
has "$r" '"server_adopt_lines": 1'
has "$r" '"server_crash_lines": 1'
# summary.txt clamps negative lost ticks like results.json: bd-1 went 12 -> 20, which is 0 lost.
hasnt "$t/run/summary.txt" ' -8'
grep -E '^bd-1 ' "$t/run/summary.txt" > "$t/bd1.txt"; grep -q ' 0$' "$t/bd1.txt" || fail "bd-1's lost ticks in summary.txt should be 0"
has "$r" '"killed": true'

# -- 5. the preflight requires a node that can take work ---------------------------------------
bad_node() {
  name=$1
  json=$2
  rc=0
  FAKE_NODE_JSON="$json" PATH="$base_path" bash "$drill" --check "${common[@]}" --out-dir "$t/n-$name" >"$t/o-$name" 2>&1 || rc=$?
  [ "$rc" = 2 ] || { cat "$t/o-$name" >&2; fail "--check should refuse a node that is $name (exit 2), got $rc"; }
}
bad_node unhealthy '{"health":"unhealthy","degraded":[],"pull_blocked":[],"images":{"w":"x"}}'
bad_node degraded '{"health":"ready","degraded":["netpol_unenforced"],"pull_blocked":[],"images":{"w":"x"}}'
bad_node pullblocked '{"health":"ready","degraded":[],"pull_blocked":["registry.test"],"images":{"w":"x"}}'
bad_node noimage '{"health":"ready","degraded":[],"pull_blocked":[],"images":{}}'
# Nested `node show --json` shape and `images: null` (cluster node) pass the preflight.
rc=0
FAKE_NODE_JSON='{"node":{"name":"drill","health":"ready","degraded":[],"pull_blocked":[],"images":null}}' PATH="$base_path" bash "$drill" --check "${common[@]}" --out-dir "$t/n-nested" >"$t/o-nested" 2>&1 || rc=$?
[ "$rc" = 0 ] || { cat "$t/o-nested" >&2; fail "nested node json with images:null should pass, got $rc"; }
bad_node nestedunhealthy '{"node":{"health":"unhealthy","degraded":[],"pull_blocked":[],"images":null}}'
has "$t/o-degraded" "degraded"
has "$t/o-noimage" "published worker image"
rc=0
PATH="$base_path" bash "$drill" --check --context k3d-drill --tickets bd-1 --out-dir "$t/n-nonode" >"$t/o-nonode" 2>&1 || rc=$?
[ "$rc" = 2 ] || fail "--check without --node should exit 2, got $rc"
has "$t/o-nonode" "--node"

# -- 6. a run that never starts aborts BEFORE the kill -----------------------------------------
rm -f "$t/state/calls" "$t/state/killed" "$t/state/ready.n" "$t/state/srv.n"
rc=0
FAKE_NO_WORKERS=1 DRILL_SLEEP_CMD=true PATH="$base_path" bash "$drill" "${common[@]}" --start-timeout-s 1 --out-dir "$t/abort" >"$t/o10" 2>&1 || rc=$?
[ "$rc" = 1 ] || { cat "$t/o10" >&2; fail "a drill whose runs never start should exit 1, got $rc"; }
[ ! -f "$t/state/killed" ] || fail "the server pod was killed although no run started"
hasnt "$t/state/calls" "delete pod"
hasnt "$t/state/calls" "scale deployment"
has "$t/abort/results.json" '"killed": false'
has "$t/abort/results.json" '"aborted": "never_started"'
has "$t/abort/results.json" '"classification": "never_started"'
has "$t/abort/summary.txt" "NOT killed"

echo "ok"
