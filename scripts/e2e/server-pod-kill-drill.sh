#!/usr/bin/env bash
# Reschedule drill (bd-7tjl2e, K8S-15; design bd-1ox9yn §3.4): delete the SERVER pod while remote
# runs are live on a cluster node, and record what happened to the runs.
#
#   scripts/e2e/server-pod-kill-drill.sh --context k3d-drill --tickets bd-a,bd-b,bd-c [options]
#   scripts/e2e/server-pod-kill-drill.sh --dry-run --tickets bd-a,bd-b     # the plan, no cluster
#   scripts/e2e/server-pod-kill-drill.sh --check   --context k3d-drill ... # read-only preflight
#
# It runs against a k3d/kind cluster that ALREADY has the `charts/archeto` server release and the
# `charts/archeto-node` controller release installed (docs/server-pod-kill-drill.md has the setup,
# the fake-agent ticket and the numbers to put in the PR). It then:
#
#   1. dispatches each ticket (`arb dispatch`, unless --no-dispatch) and waits for its worker pod;
#   2. reads each run's marker (the last line of drill-marker.txt in the pod's work tree);
#   3. kills the server pod (graceful: `kubectl delete pod`, or --kill force: grace 0), optionally
#      keeping the server down for --outage-s seconds (scale to 0, wait, scale to 1);
#   4. times pod-delete -> /readyz (through the API server's service proxy, no port-forward);
#   5. watches each worker pod and classifies the run:
#        adopted               its pod survived and is still running --adopt-observe-s after /readyz
#        collected_resumed     its pod was quiesced/fenced and a new pod for the ticket is running
#        quiesced_not_resumed  its pod went away and no new pod appeared in --settle-timeout-s
#        terminating_stuck     its pod is still Terminating at the end
#   6. reads the marker again: marker_after < marker_before is lost work (ticks, 1 per ~5 s of agent
#      time); for quiesced_not_resumed the work is "unknown" (it is not in a pod any more; check the
#      ticket's home clone / `arb worker show`).
#
# Output (--out-dir, default ./server-pod-kill-drill-<utc>): results.json (machine-readable, one key
# per line), summary.txt, controller.log and server.log (evidence excerpts).
#
# This script only ever touches the cluster named by --context (kubectl/helm always get it
# explicitly) and refuses a context that is not k3d-* or kind-* unless --allow-context. It reads
# ~/.kube/config but never writes it. It kills exactly one pod, found by label and then named.
# `ARB_HOST` / `ARB_TOKEN` must point `arb` at the server under test (node readiness, dispatch).
#
# Exit codes: 0 drill completed (the numbers are the result), 1 harness failure or a run that never
# started (the server is then NOT killed), 2 usage or
# preflight failure, 10 --fail-on-loss and some run lost work.
set -u -o pipefail

# ---- defaults ------------------------------------------------------------------------------------
CONTEXT=""
ALLOW_CONTEXT=0
SERVER_NS=archeto
SERVER_RELEASE=archeto
SERVER_DEPLOY=""
SERVER_SVC=""
SERVER_SELECTOR=""
SERVER_PORT_NAME=http
NODE_NS=wardmast-workers
NODE_RELEASE=""
NODE_NAME=""
CONTROLLER_DEPLOY=wardmast-controller
TICKETS=""
DISPATCH_ARGS="--provider claude --model haiku"
NO_DISPATCH=0
KILL=graceful
OUTAGE_S=0
WARMUP_S=90
START_TIMEOUT_S=300
READY_TIMEOUT_S=900
ADOPT_OBSERVE_S=240
SETTLE_TIMEOUT_S=600
MARKER_FILE=drill-marker.txt
FENCE_AFTER_S=""
OUT_DIR=""
MODE=run
FAIL_ON_LOSS=0

usage() {
  sed -n '2,/^set -u/p' "$0" | sed -e '$d' -e 's/^# \{0,1\}//'
  cat <<'EOF'

Options (defaults in brackets):
  --context CTX            kubectl/helm context (required except --dry-run; k3d-* / kind-*)
  --allow-context          accept a context that is not k3d-* / kind-*
  --tickets A,B,C          tickets to run (comma or space separated); N runs = N tickets
  --no-dispatch            the tickets already have live remote runs; do not run `arb dispatch`
  --dispatch-args "..."    extra `arb dispatch` flags ["--provider claude --model haiku"]
  --server-ns NS           [archeto]     --server-release R [archeto]
  --server-deploy D        [= release]   --server-svc S [= deploy]
  --server-selector SEL    server pod label selector [app.kubernetes.io/instance=<release>,app.kubernetes.io/name=archeto]
  --node-ns NS             [wardmast-workers]   --node-release R   (read-only helm status)
  --node NAME              the node's name in `arb node list` [= --node-release]; the preflight requires
                           `health: ready`, nothing degraded, no pull block and a published worker image
  --controller-deploy D    [wardmast-controller]
  --kill graceful|force    delete the pod normally, or with --grace-period=0 --force [graceful]
  --outage-s N             keep the server down N s after the kill (scale 0 -> N s -> 1) [0]
  --warmup-s N             let the runs work N s before the kill (>= snapshot interval 300 to have a
                           periodic checkpoint to fall back on) [90]
  --start-timeout-s N [300] --ready-timeout-s N [900] --adopt-observe-s N [240] --settle-timeout-s N [600]
  --marker-file NAME       the fake agent's counter file in the work tree [drill-marker.txt]
  --fence-after-s N        label only: the nodes.fence_after_s the server was configured with
  --out-dir DIR            [./server-pod-kill-drill-<utc>]
  --fail-on-loss           exit 10 when any run lost work
  --dry-run                print the plan and write a results skeleton; touch nothing
  --check                  read-only preflight (context, deployments, tools); touch nothing
EOF
}

die_usage() {
  echo "server-pod-kill-drill: $*" >&2
  exit 2
}

# ---- arguments -----------------------------------------------------------------------------------
need_value() { [ "$#" -ge 2 ] || die_usage "$1 needs a value"; }
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h | --help) usage; exit 0 ;;
    --context) need_value "$@"; CONTEXT=$2; shift 2 ;;
    --allow-context) ALLOW_CONTEXT=1; shift ;;
    --tickets) need_value "$@"; TICKETS=$2; shift 2 ;;
    --no-dispatch) NO_DISPATCH=1; shift ;;
    --dispatch-args) need_value "$@"; DISPATCH_ARGS=$2; shift 2 ;;
    --server-ns) need_value "$@"; SERVER_NS=$2; shift 2 ;;
    --server-release) need_value "$@"; SERVER_RELEASE=$2; shift 2 ;;
    --server-deploy) need_value "$@"; SERVER_DEPLOY=$2; shift 2 ;;
    --server-svc) need_value "$@"; SERVER_SVC=$2; shift 2 ;;
    --server-selector) need_value "$@"; SERVER_SELECTOR=$2; shift 2 ;;
    --node-ns) need_value "$@"; NODE_NS=$2; shift 2 ;;
    --node-release) need_value "$@"; NODE_RELEASE=$2; shift 2 ;;
    --node) need_value "$@"; NODE_NAME=$2; shift 2 ;;
    --controller-deploy) need_value "$@"; CONTROLLER_DEPLOY=$2; shift 2 ;;
    --kill) need_value "$@"; KILL=$2; shift 2 ;;
    --outage-s) need_value "$@"; OUTAGE_S=$2; shift 2 ;;
    --warmup-s) need_value "$@"; WARMUP_S=$2; shift 2 ;;
    --start-timeout-s) need_value "$@"; START_TIMEOUT_S=$2; shift 2 ;;
    --ready-timeout-s) need_value "$@"; READY_TIMEOUT_S=$2; shift 2 ;;
    --adopt-observe-s) need_value "$@"; ADOPT_OBSERVE_S=$2; shift 2 ;;
    --settle-timeout-s) need_value "$@"; SETTLE_TIMEOUT_S=$2; shift 2 ;;
    --marker-file) need_value "$@"; MARKER_FILE=$2; shift 2 ;;
    --fence-after-s) need_value "$@"; FENCE_AFTER_S=$2; shift 2 ;;
    --out-dir) need_value "$@"; OUT_DIR=$2; shift 2 ;;
    --fail-on-loss) FAIL_ON_LOSS=1; shift ;;
    --dry-run) MODE=dry-run; shift ;;
    --check) MODE=check; shift ;;
    *) die_usage "unknown option: $1 (see --help)" ;;
  esac
done

is_uint() { case "$1" in '' | *[!0-9]*) return 1 ;; *) return 0 ;; esac; }
need_uint() { is_uint "$2" || die_usage "$1 must be a non-negative integer, got '$2'"; }
need_uint --outage-s "$OUTAGE_S"
need_uint --warmup-s "$WARMUP_S"
need_uint --start-timeout-s "$START_TIMEOUT_S"
need_uint --ready-timeout-s "$READY_TIMEOUT_S"
need_uint --adopt-observe-s "$ADOPT_OBSERVE_S"
need_uint --settle-timeout-s "$SETTLE_TIMEOUT_S"
if [ -n "$FENCE_AFTER_S" ]; then is_uint "$FENCE_AFTER_S" || die_usage "--fence-after-s must be an integer"; fi
case "$KILL" in graceful | force) ;; *) die_usage "--kill must be graceful or force, got '$KILL'" ;; esac
[ -n "$TICKETS" ] || die_usage "--tickets is required (the tickets whose runs the drill starts or watches)"
TICKETS=$(printf '%s' "$TICKETS" | tr ',' ' ')
set -f
# shellcheck disable=SC2086 # word splitting is the point; globbing is off
set -- $TICKETS
set +f
N=$#
[ "$N" -ge 1 ] || die_usage "--tickets names no ticket"

[ -n "$NODE_NAME" ] || NODE_NAME=$NODE_RELEASE
[ -n "$SERVER_DEPLOY" ] || SERVER_DEPLOY=$SERVER_RELEASE
[ -n "$SERVER_SVC" ] || SERVER_SVC=$SERVER_DEPLOY
[ -n "$SERVER_SELECTOR" ] || SERVER_SELECTOR="app.kubernetes.io/instance=$SERVER_RELEASE,app.kubernetes.io/name=archeto"
WORKER_SELECTOR="app.kubernetes.io/name=wardmast-worker"
if [ "$MODE" = dry-run ]; then
  [ -n "$CONTEXT" ] || CONTEXT=k3d-archeto-drill
else
  [ -n "$CONTEXT" ] || die_usage "--context is required (the drill never uses the current context)"
fi
case "$CONTEXT" in
  k3d-* | kind-*) ;;
  *) [ "$ALLOW_CONTEXT" = 1 ] || die_usage "context '$CONTEXT' is not k3d-* or kind-*; pass --allow-context to run against it" ;;
esac
[ -n "$OUT_DIR" ] || OUT_DIR="./server-pod-kill-drill-$(date -u +%Y%m%dT%H%M%SZ)"

SLEEP_CMD=${DRILL_SLEEP_CMD:-sleep}
READYZ_PATH="/api/v1/namespaces/$SERVER_NS/services/$SERVER_SVC:$SERVER_PORT_NAME/proxy/readyz"

# ---- helpers -------------------------------------------------------------------------------------
now() { date +%s; }
nap() { "$SLEEP_CMD" "$1"; }
log() { echo "[$(date -u +%H:%M:%S)] $*" >&2; }
kc() { kubectl --context "$CONTEXT" "$@"; }

json_str() {
  # JSON string body: escape backslash and quote, drop control characters, fold newlines.
  printf '%s' "$1" | tr '\n\t' '  ' | tr -d '\000-\037' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}
js() { printf '"%s"' "$(json_str "$1")"; }
jn() { if is_uint "${1:-}"; then printf '%s' "$1"; else printf 'null'; fi; }

tickets_json() {
  out=""
  for tk in $TICKETS; do out="$out${out:+, }$(js "$tk")"; done
  printf '[%s]' "$out"
}

# ---- the plan (also what --dry-run prints) -------------------------------------------------------
plan() {
  c="kubectl --context $CONTEXT"
  echo "PLAN server-pod-kill drill: $N run(s), kill=$KILL, outage=${OUTAGE_S}s, context=$CONTEXT"
  echo "PLAN preflight:"
  echo "PLAN   $c config get-contexts -o name"
  echo "PLAN   $c -n $SERVER_NS get deployment $SERVER_DEPLOY"
  echo "PLAN   $c -n $NODE_NS get deployment $CONTROLLER_DEPLOY"
  echo "PLAN   helm --kube-context $CONTEXT -n $SERVER_NS list --filter '^$SERVER_RELEASE\$'   (chart versions)"
  [ -z "$NODE_RELEASE" ] || echo "PLAN   helm --kube-context $CONTEXT -n $NODE_NS status $NODE_RELEASE"
  echo "PLAN   $c get --raw $READYZ_PATH   (must be ready before the kill)"
  echo "PLAN   arb node show $NODE_NAME --json   (health ready, no degraded flags, no blocked pull, a published worker image)"
  if [ "$NO_DISPATCH" = 1 ]; then
    echo "PLAN dispatch: skipped (--no-dispatch), watching the live runs of: $TICKETS"
  else
    echo "PLAN dispatch:"
    for tk in $TICKETS; do echo "PLAN   arb dispatch $tk $DISPATCH_ARGS"; done
  fi
  echo "PLAN wait for each ticket's worker pod (<= ${START_TIMEOUT_S}s), then ${WARMUP_S}s warm-up:"
  echo "PLAN   $c -n $NODE_NS get pods -l $WORKER_SELECTOR -o go-template=<name uid phase deleting task run node>"
  echo "PLAN   $c -n $NODE_NS exec <pod> -c snapshotter -- sh -c 'tail -n 1 \"\$ARB_WORKTREE/$MARKER_FILE\"'   (marker_before)"
  echo "PLAN   $c -n $SERVER_NS get pods -l $SERVER_SELECTOR   (old server pod uid)"
  echo "PLAN kill the server pod ($KILL):"
  if [ "$KILL" = force ]; then
    echo "PLAN   $c -n $SERVER_NS delete pod <server pod> --grace-period=0 --force --wait=false"
  else
    echo "PLAN   $c -n $SERVER_NS delete pod <server pod> --wait=false"
  fi
  if [ "$OUTAGE_S" -gt 0 ]; then
    echo "PLAN   $c -n $SERVER_NS scale deployment $SERVER_DEPLOY --replicas=0   (right after the delete, so no replacement starts)"
    echo "PLAN   wait ${OUTAGE_S}s, then $c -n $SERVER_NS scale deployment $SERVER_DEPLOY --replicas=1"
  fi
  echo "PLAN time pod-delete -> ready (<= ${READY_TIMEOUT_S}s): a new Ready server pod uid AND"
  echo "PLAN   $c get --raw $READYZ_PATH"
  echo "PLAN watch each run ${ADOPT_OBSERVE_S}s after ready, up to ${SETTLE_TIMEOUT_S}s for a resumed pod:"
  echo "PLAN   $c -n $NODE_NS get pods -l $WORKER_SELECTOR ...; marker_after via exec as above"
  echo "PLAN evidence:"
  echo "PLAN   $c -n $NODE_NS logs deployment/$CONTROLLER_DEPLOY --since=<elapsed>s   (fence / quiesce / reconnect lines)"
  echo "PLAN   $c -n $SERVER_NS logs <new server pod> --since=<elapsed>s   (adoption / recovery lines)"
  echo "PLAN write $OUT_DIR/results.json and $OUT_DIR/summary.txt"
}

# ---- preflight (shared by --check and the real run) ----------------------------------------------
#
# The node's JSON (`arb node show --json`) is compact. With jq the top-level key is read exactly.
# Without jq a sed fallback reads it; its leading `.*` is greedy, so it takes the LAST `"<key>":`
# in the document -- a nested object (`readiness`, `registry_reach`) that reused a top-level key
# name (`health`, `degraded`) would shadow it. None does today; install jq to rule it out. An
# array value is returned whole (`[]`, `["netpol_unenforced"]`), a scalar without its quotes.
node_key() {
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$1" | jq -r --arg k "$2" \
      '(if type == "object" and (.node | type) == "object" then .node else . end) as $n
       | if ($n | type) == "object" and $n[$k] != null then ($n[$k] | if type == "string" then . else tojson end) else empty end' 2>/dev/null
  else
    printf '%s' "$1" | sed -n -E 's/.*"'"$2"'":(\[[^]]*\]|\{[^}]*\}|"[^"]*"|[^,}]*).*/\1/p' | head -n 1 | tr -d '"'
  fi
}

# A node that is merely connected can still take no work (a worker image the server could not
# publish, a failed canary, a degraded network check). Killing the server then measures nothing,
# so refuse before anything is started. The "published image" test is best effort on the node's
# reported `images`; the decisive check is that every run's pod starts (start_runs).
node_can_take_work() {
  nj=$(arb node show "$NODE_NAME" --json 2>&1) ||
    die_usage "arb node show $NODE_NAME failed: $(printf '%s' "$nj" | tail -n 2 | tr '\n' ' ')"
  printf '%s\n' "$nj" >"$OUT_DIR/node.json"
  health=$(node_key "$nj" health)
  [ "$health" = ready ] ||
    die_usage "node $NODE_NAME health is '${health:-unknown}', not 'ready' (see $OUT_DIR/node.json and arb server doctor)"
  degraded=$(node_key "$nj" degraded)
  case "$degraded" in '' | null | '[]') ;; *) die_usage "node $NODE_NAME is degraded: $degraded" ;; esac
  blocked=$(node_key "$nj" pull_blocked)
  case "$blocked" in '' | null | '[]') ;; *) die_usage "node $NODE_NAME has a blocked image pull: $blocked" ;; esac
  images=$(node_key "$nj" images)
  case "$images" in
    # Cluster nodes report `images: null` (or no key): nothing to judge here; start_runs decides.
    '' | null) ;;
    '[]' | '{}') die_usage "node $NODE_NAME reports no published worker image (images: '$images'); the server must publish it first" ;;
  esac
}

preflight() {
  command -v kubectl >/dev/null 2>&1 || die_usage "kubectl not found on PATH"
  command -v arb >/dev/null 2>&1 || die_usage "arb not found on PATH (needed for the node's readiness and to dispatch)"
  [ -n "$NODE_NAME" ] || die_usage "--node NAME (or --node-release) is required: the preflight checks the node can take work"
  # Read into a variable first: `grep -q` closing the pipe early would fail kubectl under pipefail.
  contexts=$(kc config get-contexts -o name 2>/dev/null)
  grep -qx -- "$CONTEXT" <<<"$contexts" ||
    die_usage "context '$CONTEXT' is not in the kubeconfig"
  kc -n "$SERVER_NS" get deployment "$SERVER_DEPLOY" -o name >/dev/null 2>&1 ||
    die_usage "no deployment $SERVER_DEPLOY in namespace $SERVER_NS (is the charts/archeto release installed? see --server-ns/--server-release)"
  kc -n "$NODE_NS" get deployment "$CONTROLLER_DEPLOY" -o name >/dev/null 2>&1 ||
    die_usage "no deployment $CONTROLLER_DEPLOY in namespace $NODE_NS (is charts/archeto-node installed? see --node-ns/--controller-deploy)"
  if command -v helm >/dev/null 2>&1; then
    helm --kube-context "$CONTEXT" -n "$SERVER_NS" list --filter "^$SERVER_RELEASE\$" >"$OUT_DIR/helm-server.txt" 2>&1 || true
    if [ -n "$NODE_RELEASE" ]; then
      helm --kube-context "$CONTEXT" -n "$NODE_NS" status "$NODE_RELEASE" >"$OUT_DIR/helm-node.txt" 2>&1 ||
        die_usage "helm release $NODE_RELEASE not found in $NODE_NS"
    fi
  else
    log "helm not on PATH: chart versions are not recorded"
  fi
  kc get --raw "$READYZ_PATH" >/dev/null 2>&1 ||
    die_usage "the server is not ready before the kill ($READYZ_PATH); fix that first"
  node_can_take_work
}

# ---- cluster readers -----------------------------------------------------------------------------
# One line per worker pod: name uid phase terminating|- task run node
worker_pods() {
  kc -n "$NODE_NS" get pods -l "$WORKER_SELECTOR" -o go-template='{{range .items}}{{.metadata.name}} {{.metadata.uid}} {{.status.phase}} {{if .metadata.deletionTimestamp}}terminating{{else}}-{{end}} {{index .metadata.labels "wardmast.dev/task"}} {{index .metadata.labels "wardmast.dev/run"}} {{.spec.nodeName}}{{"\n"}}{{end}}' 2>/dev/null
}

# One line per server pod: uid live|terminating Ready-status
server_pods() {
  kc -n "$SERVER_NS" get pods -l "$SERVER_SELECTOR" -o go-template='{{range .items}}{{.metadata.uid}} {{if .metadata.deletionTimestamp}}terminating{{else}}live{{end}} {{range .status.conditions}}{{if eq .type "Ready"}}{{.status}}{{end}}{{end}}{{"\n"}}{{end}}' 2>/dev/null
}

server_ready_uid() { server_pods | awk '$2 == "live" && $3 == "True" { print $1; exit }'; }

# The run's marker: the last line of the counter file in the work tree (an integer, or empty).
# The resume point of a run's counter file: the last checkpoint tick before the first drop in the
# sequence (a restarted loop counts from 1 again). With no drop nothing is printed and lost_for
# falls back to pre-kill - current tick.
read_resume_point() {
  m=$(kc -n "$NODE_NS" exec "$1" -c snapshotter -- sh -c "cat \"\$ARB_WORKTREE/$MARKER_FILE\"" 2>/dev/null | tr -d ' \r' |
    awk '/^[0-9]+$/ { if (n++ > 0 && r == "" && $1 + 0 <= p + 0) r = p; p = $1 } END { if (r != "") print r }')
  if is_uint "$m"; then printf '%s' "$m"; fi
}

read_marker() {
  m=$(kc -n "$NODE_NS" exec "$1" -c snapshotter -- sh -c "tail -n 1 \"\$ARB_WORKTREE/$MARKER_FILE\"" 2>/dev/null | tr -d ' \r\n')
  if is_uint "$m"; then printf '%s' "$m"; fi
}

# ---- per-run state lives in files: $WORK/r.<i>.<field> -------------------------------------------
fld() { cat "$WORK/r.$1.$2" 2>/dev/null || true; }
setf() { printf '%s' "$3" >"$WORK/r.$1.$2"; }

# Pod line of the ticket's pod with this uid, or empty.
pod_by_uid() { worker_pods | awk -v u="$1" '$2 == u { print; exit }'; }
# A running, non-terminating pod for the ticket that is not the original one.
new_pod_for() { worker_pods | awk -v t="$1" -v u="$2" '$5 == t && $2 != u && $3 == "Running" && $4 == "-" { print; exit }'; }

# ---- the steps -----------------------------------------------------------------------------------
start_runs() {
  i=0
  for tk in $TICKETS; do
    i=$((i + 1))
    setf "$i" ticket "$tk"
    if [ "$NO_DISPATCH" = 0 ]; then
      log "dispatching $tk"
      # shellcheck disable=SC2086 # DISPATCH_ARGS is a list of flags
      arb dispatch "$tk" $DISPATCH_ARGS >"$WORK/dispatch.$i.out" 2>&1 ||
        log "arb dispatch $tk failed: $(tail -n 3 "$WORK/dispatch.$i.out" | tr '\n' ' ')"
    fi
  done
  deadline=$(($(now) + START_TIMEOUT_S))
  i=0
  for tk in $TICKETS; do
    i=$((i + 1))
    while :; do
      line=$(worker_pods | awk -v t="$tk" '$5 == t && $3 == "Running" && $4 == "-" { print; exit }')
      if [ -n "$line" ]; then
        # shellcheck disable=SC2086 # the line is name uid phase - task run node
        set -- $line
        setf "$i" pod "$1"; setf "$i" uid "$2"; setf "$i" run "$6"; setf "$i" node "${7:-}"
        break
      fi
      if [ "$(now)" -ge "$deadline" ]; then
        setf "$i" class never_started
        log "no running worker pod for $tk within ${START_TIMEOUT_S}s"
        break
      fi
      nap 3
    done
  done
}

record_markers_before() {
  i=0
  for _tk in $TICKETS; do
    i=$((i + 1))
    pod=$(fld "$i" pod)
    [ -n "$pod" ] || continue
    setf "$i" marker_before "$(read_marker "$pod")"
  done
}

kill_server() {
  OLD_SERVER_POD=$(kc -n "$SERVER_NS" get pods -l "$SERVER_SELECTOR" -o go-template='{{range .items}}{{if not .metadata.deletionTimestamp}}{{.metadata.name}}{{"\n"}}{{end}}{{end}}' 2>/dev/null | head -n 1)
  OLD_SERVER_UID=$(server_pods | awk '$2 == "live" { print $1; exit }')
  [ -n "$OLD_SERVER_POD" ] || { log "no live server pod found by selector $SERVER_SELECTOR"; exit 1; }
  log "killing server pod $OLD_SERVER_POD ($KILL)"
  T_KILL=$(now)
  if [ "$KILL" = force ]; then
    kc -n "$SERVER_NS" delete pod "$OLD_SERVER_POD" --grace-period=0 --force --wait=false >"$WORK/kill.out" 2>&1
  else
    kc -n "$SERVER_NS" delete pod "$OLD_SERVER_POD" --wait=false >"$WORK/kill.out" 2>&1
  fi || { log "delete failed: $(cat "$WORK/kill.out")"; exit 1; }
  T_SCALE_UP=""
  if [ "$OUTAGE_S" -gt 0 ]; then
    # No replacement may start during the outage: scale to 0 right after the delete.
    kc -n "$SERVER_NS" scale deployment "$SERVER_DEPLOY" --replicas=0 >>"$WORK/kill.out" 2>&1 || { log "scale 0 failed"; exit 1; }
    log "server held down for ${OUTAGE_S}s"
    nap "$OUTAGE_S"
    T_SCALE_UP=$(now)
    kc -n "$SERVER_NS" scale deployment "$SERVER_DEPLOY" --replicas=1 >>"$WORK/kill.out" 2>&1 || { log "scale 1 failed"; exit 1; }
  fi
}

wait_ready() {
  deadline=$((T_KILL + READY_TIMEOUT_S + OUTAGE_S))
  T_READY=""
  while [ "$(now)" -lt "$deadline" ]; do
    uid=$(server_ready_uid)
    if [ -n "$uid" ] && [ "$uid" != "${OLD_SERVER_UID:-}" ] && kc get --raw "$READYZ_PATH" >/dev/null 2>&1; then
      T_READY=$(now)
      NEW_SERVER_UID=$uid
      return 0
    fi
    nap 1
  done
  return 1
}

classify_runs() {
  [ -n "$T_READY" ] || T_READY=$(now)
  observe_until=$((T_READY + ADOPT_OBSERVE_S))
  settle_until=$((T_READY + SETTLE_TIMEOUT_S))
  [ "$settle_until" -ge "$observe_until" ] || settle_until=$observe_until
  i=0
  for tk in $TICKETS; do
    i=$((i + 1))
    [ "$(fld "$i" class)" != never_started ] || continue
    uid=$(fld "$i" uid)
    while :; do
      orig=$(pod_by_uid "$uid")
      state="gone"
      if [ -n "$orig" ]; then
        # shellcheck disable=SC2086 # name uid phase terminating|- task run node
        set -- $orig
        if [ "$4" = terminating ] || [ "$3" != Running ]; then state=terminating; else state=alive; fi
      fi
      if [ "$state" = alive ] && [ "$(now)" -ge "$observe_until" ]; then
        setf "$i" class adopted
        break
      fi
      if [ "$state" != alive ]; then
        np=$(new_pod_for "$tk" "$uid")
        if [ -n "$np" ]; then
          # shellcheck disable=SC2086
          set -- $np
          setf "$i" new_pod "$1"; setf "$i" new_run "$6"; setf "$i" class collected_resumed
          # Tick of the restored checkpoint, sampled as soon as the new pod is seen: the loop carries on
          # from the restored tail, so the counter file never shows the rewind later.
          setf "$i" restored_tick "$(read_marker "$1")"
          break
        fi
      fi
      if [ "$(now)" -ge "$settle_until" ]; then
        if [ "$state" = terminating ]; then setf "$i" class terminating_stuck; else setf "$i" class quiesced_not_resumed; fi
        break
      fi
      nap 3
    done
    case "$(fld "$i" class)" in
      adopted) setf "$i" marker_after "$(read_marker "$(fld "$i" pod)")"; setf "$i" resume_point "$(read_resume_point "$(fld "$i" pod)")" ;;
      collected_resumed) setf "$i" marker_after "$(read_marker "$(fld "$i" new_pod)")"; setf "$i" resume_point "$(read_resume_point "$(fld "$i" new_pod)")" ;;
    esac
  done
}

collect_evidence() {
  since=$(($(now) - T_KILL + 30))
  # The controller may have restarted after the kill: take the previous container's log too.
  { kc -n "$NODE_NS" logs "deployment/$CONTROLLER_DEPLOY" --previous --since="${since}s" 2>/dev/null || true
    kc -n "$NODE_NS" logs "deployment/$CONTROLLER_DEPLOY" --since="${since}s" 2>&1 || true
  } >"$OUT_DIR/controller.log"
  new_server=$(kc -n "$SERVER_NS" get pods -l "$SERVER_SELECTOR" -o go-template='{{range .items}}{{if not .metadata.deletionTimestamp}}{{.metadata.name}}{{"\n"}}{{end}}{{end}}' 2>/dev/null | head -n 1)
  if [ -n "$new_server" ]; then
    kc -n "$SERVER_NS" logs "$new_server" --since="${since}s" >"$OUT_DIR/server.log" 2>&1 || true
  else
    : >"$OUT_DIR/server.log"
  fi
  count() { n=$(grep -c -i -- "$2" "$1" 2>/dev/null) || true; printf '%s' "${n:-0}"; }
  count_re() { n=$(grep -c -i -E -- "$2" "$1" 2>/dev/null) || true; printf '%s' "${n:-0}"; }
  EV_FENCED=$(count "$OUT_DIR/controller.log" "node agent fenced")
  EV_QUIESCED=$(count "$OUT_DIR/controller.log" "does not know run")
  EV_HOLDING=$(count "$OUT_DIR/controller.log" "holding run")
  EV_DISCONNECTS=$(count "$OUT_DIR/controller.log" "node agent disconnected")
  EV_ADOPT_SERVER=$(count_re "$OUT_DIR/server.log" "adopted by a new Worker|adopted its run")
  EV_RECOVER_SERVER=$(count "$OUT_DIR/server.log" "Nodes.Recovery")
  EV_CRASH_SERVER=$(count "$OUT_DIR/server.log" "crashed")
}

# ---- results -------------------------------------------------------------------------------------
diff_or_empty() {
  if is_uint "$1" && is_uint "$2"; then
    if [ "$2" -lt "$1" ]; then echo $(($1 - $2)); else echo 0; fi
  fi
}

# Lost ticks = pre-kill tick - the tick the resumed run restarted from (its resume point); with no
# resume point known, fall back to pre-kill - current tick (clamped at 0).
lost_for() {
  mb=$(fld "$1" marker_before); rp=$(fld "$1" resume_point)
  is_uint "$rp" || rp=$(fld "$1" restored_tick)
  if is_uint "$rp"; then diff_or_empty "$mb" "$rp"; else diff_or_empty "$mb" "$(fld "$1" marker_after)"; fi
}

write_results() {
  n_adopted=0; n_collected=0; n_quiesced=0; n_other=0
  runs_json=""
  i=0
  for tk in $TICKETS; do
    i=$((i + 1))
    class=$(fld "$i" class)
    [ -n "$class" ] || class=unknown
    mb=$(fld "$i" marker_before)
    ma=$(fld "$i" marker_after)
    lost_ticks=""
    case "$class" in
      adopted) n_adopted=$((n_adopted + 1)) ;;
      collected_resumed) n_collected=$((n_collected + 1)) ;;
      quiesced_not_resumed) n_quiesced=$((n_quiesced + 1)) ;;
      *) n_other=$((n_other + 1)) ;;
    esac
    case "$class" in
      adopted | collected_resumed)
        if is_uint "$mb" && is_uint "$ma"; then
          lost_ticks=$(lost_for "$i"); if [ "$lost_ticks" -gt 0 ]; then work_lost=true; else work_lost=false; fi
        else
          work_lost='"unknown"'
        fi
        ;;
      *) work_lost='"unknown"' ;;
    esac
    run_json=$(printf '    {\n      "ticket": %s,\n      "run": %s,\n      "pod": %s,\n      "k8s_node": %s,\n      "classification": %s,\n      "resumed_run": %s,\n      "resumed_pod": %s,\n      "marker_before": %s,\n      "marker_after": %s,\n      "lost_ticks": %s,\n      "work_lost": %s\n    }' \
      "$(js "$tk")" "$(js "$(fld "$i" run)")" "$(js "$(fld "$i" pod)")" "$(js "$(fld "$i" node)")" "$(js "$class")" \
      "$(js "$(fld "$i" new_run)")" "$(js "$(fld "$i" new_pod)")" "$(jn "$mb")" "$(jn "$ma")" "$(jn "$lost_ticks")" "$work_lost")
    runs_json="$runs_json${runs_json:+,
}$run_json"
  done
  # "unknown" for a quiesced run is not a measured loss; any_work_lost counts only measured ones.
  measured_loss=false
  grep -q '"work_lost": true' <<<"$runs_json" && measured_loss=true

  restart_s=""; boot_s=""
  if [ -n "${T_READY:-}" ] && [ -n "${T_KILL:-}" ]; then restart_s=$((T_READY - T_KILL)); fi
  if [ -n "${T_READY:-}" ] && [ -n "${T_SCALE_UP:-}" ]; then boot_s=$((T_READY - T_SCALE_UP)); fi

  cat >"$OUT_DIR/results.json" <<EOF
{
  "drill": "server-pod-kill",
  "ticket": "bd-7tjl2e",
  "mode": "$MODE",
  "killed": $KILLED,
  "aborted": $(js "$ABORTED"),
  "started_utc": $(js "$STARTED_UTC"),
  "context": $(js "$CONTEXT"),
  "params": {
    "kill": $(js "$KILL"),
    "outage_s": $OUTAGE_S,
    "warmup_s": $WARMUP_S,
    "adopt_observe_s": $ADOPT_OBSERVE_S,
    "settle_timeout_s": $SETTLE_TIMEOUT_S,
    "fence_after_s_configured": $(jn "$FENCE_AFTER_S"),
    "restart_grace_s_builtin": 180,
    "tickets": $(tickets_json),
    "server_release": $(js "$SERVER_RELEASE"),
    "node_release": $(js "$NODE_RELEASE")
  },
  "restart_time_s": $(jn "$restart_s"),
  "boot_time_after_scale_up_s": $(jn "$boot_s"),
  "server_pod_uid_before": $(js "${OLD_SERVER_UID:-}"),
  "server_pod_uid_after": $(js "${NEW_SERVER_UID:-}"),
  "runs_total": $N,
  "adopted": $n_adopted,
  "collected_resumed": $n_collected,
  "quiesced_not_resumed": $n_quiesced,
  "other": $n_other,
  "any_work_lost": $measured_loss,
  "evidence": {
    "controller_log": $(js "controller.log"),
    "server_log": $(js "server.log"),
    "controller_fenced_lines": ${EV_FENCED:-0},
    "controller_quiesce_lines": ${EV_QUIESCED:-0},
    "controller_hold_lines": ${EV_HOLDING:-0},
    "controller_disconnect_lines": ${EV_DISCONNECTS:-0},
    "server_adopt_lines": ${EV_ADOPT_SERVER:-0},
    "server_recover_lines": ${EV_RECOVER_SERVER:-0},
    "server_crash_lines": ${EV_CRASH_SERVER:-0}
  },
  "runs": [
$runs_json
  ]
}
EOF
  LOSS=0
  if [ "$measured_loss" = true ]; then LOSS=1; fi
}

write_summary() {
  {
    echo "Server pod kill drill (bd-7tjl2e) - $MODE - $STARTED_UTC"
    echo "context=$CONTEXT kill=$KILL outage=${OUTAGE_S}s runs=$N fence_after_s=${FENCE_AFTER_S:-default} restart_grace_s=180 (built in)"
    if [ "$MODE" = dry-run ]; then
      echo "dry-run: nothing was executed; see the PLAN lines on stdout"
      return 0
    fi
    if [ -n "$ABORTED" ]; then
      echo "ABORTED before the kill ($ABORTED): the server pod was NOT killed; runs: $(for i in $(seq 1 "$N"); do printf "%s=%s " "$(fld "$i" ticket)" "$(fld "$i" class)"; done)"
      return 0
    fi
    echo "server restart (pod delete -> ready): ${restart_s:-n/a} s"
    [ -z "${boot_s:-}" ] || echo "server boot after scale-up -> ready: $boot_s s"
    echo "adopted=$n_adopted collected_resumed=$n_collected quiesced_not_resumed=$n_quiesced other=$n_other"
    echo "controller log: fenced=${EV_FENCED:-0} quiesce=${EV_QUIESCED:-0} hold=${EV_HOLDING:-0} disconnects=${EV_DISCONNECTS:-0}"
    echo "server log: adopted=${EV_ADOPT_SERVER:-0} recovery_lines=${EV_RECOVER_SERVER:-0} crashed=${EV_CRASH_SERVER:-0}"
    echo
    printf '%-14s %-22s %-8s %-8s %s\n' ticket class before after lost_ticks
    i=0
    for tk in $TICKETS; do
      i=$((i + 1))
      printf '%-14s %-22s %-8s %-8s %s\n' "$tk" "$(fld "$i" class)" "$(fld "$i" marker_before)" "$(fld "$i" marker_after)" \
        "$(lost_for "$i")"
    done
    echo
    echo "lost work measured: $measured_loss  (a quiesced_not_resumed run is 'unknown': check the ticket's home clone)"
  } >"$OUT_DIR/summary.txt"
}

# ---- main ----------------------------------------------------------------------------------------
STARTED_UTC=$(date -u +%Y-%m-%dT%H:%M:%SZ)
mkdir -p "$OUT_DIR" || { echo "server-pod-kill-drill: cannot create $OUT_DIR" >&2; exit 1; }
WORK=$(mktemp -d "${TMPDIR:-/tmp}/kill-drill.XXXXXX") || exit 1
trap 'rm -rf "$WORK"' EXIT
OLD_SERVER_UID=""; NEW_SERVER_UID=""; T_KILL=""; T_READY=""; T_SCALE_UP=""
EV_FENCED=0; EV_QUIESCED=0; EV_HOLDING=0; EV_DISCONNECTS=0; EV_ADOPT_SERVER=0; EV_RECOVER_SERVER=0; EV_CRASH_SERVER=0
n_adopted=0; n_collected=0; n_quiesced=0; n_other=0; measured_loss=false; restart_s=""; boot_s=""; LOSS=0
KILLED=false; ABORTED=""

case "$MODE" in
  dry-run)
    plan
    i=0
    for tk in $TICKETS; do i=$((i + 1)); setf "$i" ticket "$tk"; setf "$i" class planned; done
    write_results
    write_summary
    echo "dry-run ok: wrote $OUT_DIR/results.json"
    exit 0
    ;;
  check)
    preflight
    echo "check ok: context $CONTEXT, server $SERVER_NS/$SERVER_DEPLOY ready, controller $NODE_NS/$CONTROLLER_DEPLOY present"
    exit 0
    ;;
esac

preflight
start_runs

# A drill with a run that never started measures nothing: do not touch the server.
unstarted=0
i=0
for _tk in $TICKETS; do
  i=$((i + 1))
  if [ "$(fld "$i" class)" = never_started ]; then unstarted=$((unstarted + 1)); else setf "$i" class not_killed; fi
done
if [ "$unstarted" -gt 0 ]; then
  ABORTED="never_started"
  log "ABORT: $unstarted of $N run(s) never started within ${START_TIMEOUT_S}s; the server pod was NOT killed"
  write_results
  write_summary
  echo "aborted before the kill (never_started): $OUT_DIR/results.json" >&2
  exit 1
fi

log "warm-up ${WARMUP_S}s"
nap "$WARMUP_S"
record_markers_before
KILLED=true
kill_server
if wait_ready; then
  log "server ready $((T_READY - T_KILL))s after the kill"
else
  log "server not ready within the timeout"
  T_READY=""
fi
classify_runs
collect_evidence
write_results
write_summary
cat "$OUT_DIR/summary.txt"
echo "results: $OUT_DIR/results.json"
if [ "$FAIL_ON_LOSS" = 1 ] && [ "$LOSS" = 1 ]; then exit 10; fi
exit 0
