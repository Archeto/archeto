#!/usr/bin/env bash
#
# Move a Wardmast install to the Archeto install footprint (R5, bd-irzu6a;
# docs/migrate-to-archeto.md, docs/rename/archeto.md phase 4). Run it once on
# each host that has a `~/.wardmast` install (the operator's laptop, the box that
# runs the primary), after the release that carries this script is deployed:
#
#   systemctl --user stop wardmast.service      # the script refuses while it runs
#   scripts/migrate-to-archeto.sh [--dry-run]
#   systemctl --user start archeto.service
#   archeto doctor
#
#   scripts/migrate-to-archeto.sh --rollback [--dry-run]   # the way back
#
# Steps, in order (the playbook's 1-6 and 8; the cluster step 7 is R6). Each
# checks its own precondition, so a re-run (or a run that stopped half way)
# finishes the job and a finished migration is a no-op:
#
#   1. Refuses while a server runs: wardmast.service / archeto.service active,
#      the com.wardmast.server / com.archeto.server launchd job running, or a
#      pid file in the data home naming a live BEAM. Refuses when both
#      ~/.wardmast and ~/.archeto are real directories, and when ~/.arbiter is
#      still one (run scripts/migrate-from-arbiter.sh first).
#   2. Moves ~/.wardmast to ~/.archeto (one same-filesystem rename: DB,
#      releases, snapshots, logs, cookie) and leaves ~/.wardmast as a symlink to
#      it. Absolute links inside (`current`, ...) are repointed; log/wardmast.log*
#      become log/archeto.log* and the logrotate config follows.
#   3. Renames wardmast.env to archeto.env (mode kept, 0600) and keeps the
#      original as archeto.env.pre-migrate. Operator keys on REWRITE_KEYS are
#      renamed to ARCHETO_*, keeping whichever spelling wins today
#      (ARCHETO_ > WARDMAST_ > ARB_ > ARBITER_, the Archeto.Env chain) and
#      dropping the shadowed ones; <home>/.wardmast inside values becomes
#      <home>/.archeto. Never touched: any line naming a *_CLOAK_KEY* variable
#      (name and value, byte for byte), the worker contract (ARB_TOKEN,
#      ARB_NODE_*, ARBITER_MCP_TOKEN, ...), and keys not on the list.
#   4. Writes archeto.service (+ drop-ins, archeto-logrotate.*) transformed from
#      the units you have, so local tuning survives, with the same key renames
#      and ExecStart on current/bin/archeto; disables the old ones and parks them
#      as *.pre-archeto, out of systemd's search path; enables the new unit
#      (does NOT start it). A LaunchAgent (macOS) becomes com.archeto.server the
#      same way. System-wide units and LaunchDaemons are reported, not touched
#      (this script never uses sudo).
#   5. Moves ~/.config/wardmast (the recorded checkout) to ~/.config/archeto,
#      the checkout's .wardmast.env to .archeto.env (and .run-server.sh with it),
#      and the provider logins in ~/.cache/arbiter/worker-* to ~/.cache/archeto/,
#      leaving symlinks at the old paths. Skipped while a worker scope runs.
#      Run sandboxes (~/.cache/arbiter/scratch) and the dev roots
#      (~/dev/arbiter-worktrees, ...) stay: live git worktrees name them.
#   6. Sessions: a running session's dead-man switch watches a heartbeat file
#      named after the data-home path; the new name is hard-linked to the old
#      one so the restarted server keeps it fed.
#   8. Prints what to do next: start the unit, `archeto doctor`, the MCP
#      migrate, a dispatch and a node join.
#
# The database file keeps its name (arbiter.sqlite3), and so do the
# single-instance lock (wardmast.pid) and release.cookie.
#
# Exit codes: 0 migrated / rolled back / nothing to do, 1 refused or failed,
# 2 bad usage.

set -euo pipefail

# ---- the names this migration moves from and to --------------------------------
# A later rename copies this file and changes these lines.

FROM=wardmast
FROM_TITLE=Wardmast
TO=archeto
TO_TITLE=Archeto
# The name before FROM: `scripts/migrate-from-arbiter.sh` moved its data home to
# FROM's but left the worker cache dir under its name.
OLDER=arbiter

# Operator-facing variables renamed to ARCHETO_<NAME> (and <NAME>_REF): every
# reader goes through Archeto.Env, which reads ARCHETO_ first
# (ArchetoCli.Scripts.MigrateToArchetoTest checks that). Deliberately absent:
# the cloak keys (never touched), the worker contract (HOST, WORKSPACE, TOKEN,
# NODE_*, ...), and variables something still reads under one spelling only
# (FIPS, DB_*, UPDATE_FEED, FORGE_CA_BUNDLE, ...).
REWRITE_KEYS="ACCOUNTS_ROOT API_MAX_CONCURRENCY BACKUP_DEST BACKUP_SRC BIND_ADDRESS BRIDGE_STREAM_LOG_LEVEL BRIDGE_TLS12_ONLY CLI_FETCHER COORDINATOR_SESSION_DIRS DASHBOARD_TAILSCALE_LOGINS DASHBOARD_TRUST_LOOPBACK DATA_HOME GITHUB_API IMAGE_ROOT INSTALL_BIN MEMORY_ROOT OUTPUT_LOG_ROOT PODMAN_PROBE_IMAGE PORT PRIMARY_CHECKOUT RELEASE_REPO SCRATCH_ROOT SECRET_CACHE_TTL SERVER_LOG SESSIONS_ROOT SOCKET_ROOT UPDATE_CHECK UPDATE_CHECK_INTERVAL_HOURS WORKER_JAIL_UNMASK WORKER_MEMORY_MAX WORKER_TMP_ROOT WORKTREE_ROOT"

usage() {
  cat <<EOF
Usage: scripts/migrate-to-archeto.sh [--dry-run] [--rollback] [--help]

Move a $FROM_TITLE install (~/.$FROM, $FROM.service, $FROM.env) to the $TO_TITLE
install footprint (~/.$TO, $TO.service, $TO.env). Idempotent; refuses while the
server is running. See docs/migrate-to-archeto.md.

  --dry-run   show what would change, change nothing
  --rollback  undo a migration: back to ~/.$FROM, $FROM.service, $FROM.env
  --help      this text
EOF
}

DRY_RUN=0
MODE=migrate
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --rollback) MODE=rollback ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "unknown argument: $arg" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [ -z "${HOME:-}" ]; then
  echo "error: HOME is not set" >&2
  exit 1
fi

OLD="$HOME/.$FROM"
NEW="$HOME/.$TO"
CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
CACHE_HOME="${XDG_CACHE_HOME:-$HOME/.cache}"
UNITS="$CONFIG_HOME/systemd/user"
AGENTS="$HOME/Library/LaunchAgents"
LABEL_FROM="com.$FROM.server"
LABEL_TO="com.$TO.server"
PARK=".pre-$TO"
SETASIDE=".rolled-back"
KEEP="@@$TO-keep@@"
CHANGED=0
SYSTEMD_TODO=""
STARTS=""

say() { printf '%s\n' "$*"; }
note() {
  say "  $*"
  CHANGED=1
}
die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}
dry() { [ "$DRY_RUN" = 1 ]; }

# ---- text rewrites ---------------------------------------------------------------

# Escape a literal for a sed -E regex with `#` as the delimiter, and for the
# replacement side.
re_escape() { printf '%s' "$1" | sed -e 's/[][\.*^$#/+?(){}|]/\\&/g'; }
HOME_RE="$(re_escape "$HOME")"

# stdin -> stdout: paths, file and unit names. A line the key pass marked with
# $KEEP (a cloak-key line) goes through untouched.
rewrite_paths() {
  sed -E \
    -e "/^${KEEP}/b" \
    -e "s#(${HOME_RE}|~|%h|\\\$HOME|\\\$\\{HOME\\})/\\.${FROM}(/|[^A-Za-z0-9_.-]|\$)#\\1/.${TO}\\2#g" \
    -e "s#(/\\.${TO}/)${FROM}\\.env#\\1${TO}.env#g" \
    -e "s#(/\\.${TO}/log/)${FROM}\\.log#\\1${TO}.log#g" \
    -e "s#(/current/bin/|/releases/[^/[:space:]'\"]+/bin/)${FROM}([[:space:]'\"]|\$)#\\1${TO}\\2#g" \
    -e "s#${FROM}-logrotate\\.(service|timer)#${TO}-logrotate.\\1#g" \
    -e "s#(^|[^A-Za-z0-9_.-])${FROM}\\.service#\\1${TO}.service#g" \
    -e "s#(^|[^A-Za-z0-9_.-])com\\.${FROM}\\.server#\\1com.${TO}.server#g" \
    -e "s#(^|[^A-Za-z0-9_.-])\\.${FROM}\\.env#\\1.${TO}.env#g" \
    -e "s#^(Description=.*)${FROM_TITLE}#\\1${TO_TITLE}#"
}

strip_keep() { sed -e "s/^${KEEP}//"; }

# ---- key renames -------------------------------------------------------------------
#
# One awk program, two passes. `plan` reads every file that feeds the server's
# environment (the env file, the unit and its drop-ins, the LaunchAgent plist,
# the checkout's own env file) and prints, per REWRITE_KEYS name set anywhere,
# the spelling that wins today, or SKIP when a rename could change what the
# server sees (the key sits in a multi-assignment Environment= line, or its
# winning spelling is empty, which Archeto.Env treats as unset for DATA_HOME).
# `apply` then rewrites one file: the winning spelling becomes ARCHETO_<NAME>,
# shadowed spellings are dropped, and a *_CLOAK_KEY* line is marked $KEEP.
# Three syntaxes: env files (NAME=value, optional `export`), systemd units
# (Environment=NAME=value / Environment="NAME=value"), plists (<key>NAME</key>
# then <string>value</string>).

KEYS_AWK='
function init(   n, i, k) {
  n = split(keys, k, " ")
  for (i = 1; i <= n; i++) { WANT[k[i]] = 1; WANT[k[i] "_REF"] = 1 }
  ORDER[1] = "ARCHETO"; ORDER[2] = "WARDMAST"; ORDER[3] = "ARB"; ORDER[4] = "ARBITER"
}
function style(f) {
  if (f ~ /\.plist($|\.)/) return "plist"
  if (f ~ /\.(service|timer|conf)$/) return "unit"
  return "env"
}
# The REWRITE_KEYS name `n` spells (setting PFX to its prefix), or "".
function classify(n,   i, p) {
  for (i = 1; i <= 4; i++) {
    p = ORDER[i] "_"
    if (index(n, p) == 1 && (substr(n, length(p) + 1) in WANT)) {
      PFX = ORDER[i]
      return substr(n, length(p) + 1)
    }
  }
  return ""
}
# 1: an assignment (NAME, VALUE set), 2: a multi-assignment unit line (REST
# set), 0: anything else.
function parse(line, st,   rest) {
  if (st == "plist") {
    if (line ~ /^[ \t]*<key>[A-Za-z_][A-Za-z0-9_]*<\/key>[ \t]*$/) {
      NAME = line; sub(/^[ \t]*<key>/, "", NAME); sub(/<\/key>[ \t]*$/, "", NAME)
      VALUE = "?"
      return 1
    }
    return 0
  }
  if (st == "unit") {
    if (line !~ /^Environment=/) return 0
    rest = substr(line, 13)
    if (rest ~ /^"[A-Za-z_][A-Za-z0-9_]*=[^"]*"[ \t]*$/) {
      sub(/^"/, "", rest); sub(/"[ \t]*$/, "", rest)
    } else if (rest !~ /^[A-Za-z_][A-Za-z0-9_]*=[^ \t"]*[ \t]*$/) {
      REST = rest
      return 2
    }
    sub(/[ \t]*$/, "", rest)
    NAME = rest; sub(/=.*/, "", NAME)
    VALUE = rest; sub(/^[^=]*=/, "", VALUE)
    return 1
  }
  if (line ~ /^[ \t]*(export[ \t]+)?[A-Za-z_][A-Za-z0-9_]*=/) {
    rest = line; sub(/^[ \t]*(export[ \t]+)?/, "", rest)
    NAME = rest; sub(/=.*/, "", NAME)
    VALUE = rest; sub(/^[^=]*=/, "", VALUE); sub(/[ \t\r]*$/, "", VALUE)
    if (VALUE == "\"\"" || VALUE == "\047\047") VALUE = ""
    return 1
  }
  return 0
}
function plist_value(line,   v) {
  if (line ~ /<string\/>/) return ""
  v = line; sub(/^[ \t]*<string>/, "", v); sub(/<\/string>[ \t]*$/, "", v)
  return v
}
BEGIN { init() }
pass == "plan" {
  if (FNR == 1) { st = style(FILENAME); pend = "" }
  if (pend != "") { if (plist_value($0) == "") EMPTY[pend] = 1; pend = "" }
  r = parse($0, st)
  if (r == 1) {
    k = classify(NAME)
    if (k != "") {
      SEEN[k] = 1; HAS[k, PFX] = 1
      if (st == "plist") pend = k SUBSEP PFX
      else if (VALUE == "") EMPTY[k, PFX] = 1
    }
  } else if (r == 2) {
    rest = REST
    while (match(rest, /[A-Za-z_][A-Za-z0-9_]*=/)) {
      k = classify(substr(rest, RSTART, RLENGTH - 1))
      rest = substr(rest, RSTART + RLENGTH)
      if (k != "") { SEEN[k] = 1; HAS[k, PFX] = 1; SKIP[k] = 1 }
    }
  }
  next
}
pass == "apply" {
  if (FNR == 1) {
    st = style(FILENAME); drop = 0; keepnext = 0
    n = split(plan, L, ";")
    for (i = 1; i <= n; i++) if (split(L[i], f, " ") == 2) W[f[1]] = f[2]
  }
  if (drop) { drop = 0; if ($0 ~ /<string/) next }
  if (keepnext) { keepnext = 0; print keep $0; next }
  if ($0 ~ /_CLOAK_KEY/) { print keep $0; if (st == "plist") keepnext = 1; next }
  line = $0
  if (parse(line, st) == 1) {
    k = classify(NAME)
    if (k != "" && (k in W) && W[k] != "SKIP") {
      if (PFX != W[k]) { if (st == "plist") drop = 1; next }
      if (PFX != "ARCHETO") {
        i = index(line, PFX "_" k)
        line = substr(line, 1, i - 1) "ARCHETO_" k substr(line, i + length(PFX "_" k))
      }
    }
  }
  print line
}
END {
  if (pass != "plan") exit
  for (k in SEEN) {
    w = ""
    for (i = 1; i <= 4; i++) if ((k, ORDER[i]) in HAS) { w = ORDER[i]; break }
    if ((k in SKIP) || ((k, w) in EMPTY)) printf "%s SKIP;", k
    else printf "%s %s;", k, w
  }
}
'

PLAN=""
PLAN_SKIPPED=""

# compute_plan FILE...: fill PLAN ("KEY WINNER;...") from the files that exist.
compute_plan() {
  local f files=()
  for f in "$@"; do
    if [ -f "$f" ]; then files+=("$f"); fi
  done
  [ "${#files[@]}" -gt 0 ] || return 0
  PLAN="$(awk -v pass=plan -v keys="$REWRITE_KEYS" "$KEYS_AWK" "${files[@]}")"
  PLAN_SKIPPED="$(printf '%s' "$PLAN" | tr ';' '\n' | awk '$2 == "SKIP" { printf "%s ", $1 }')"
}

# transform FILE: the migrated text of FILE on stdout (keys, then paths).
transform() {
  awk -v pass=apply -v keys="$REWRITE_KEYS" -v plan="$PLAN" -v keep="$KEEP" "$KEYS_AWK" "$1" |
    rewrite_paths | strip_keep
}

# ---- 1. refuse while a server runs ------------------------------------------------

service_active() {
  command -v systemctl >/dev/null 2>&1 || return 1
  systemctl --user is-active --quiet "$1" 2>/dev/null
}

# (Output captured first: under pipefail, `launchctl list | grep -q` can report
# "not running" when grep's early exit SIGPIPEs launchctl.)
agent_running() {
  local out
  command -v launchctl >/dev/null 2>&1 || return 1
  out="$(launchctl list "$1" 2>/dev/null)" || return 1
  case "$out" in
    *'"PID" = '[0-9]*) return 0 ;;
  esac
  return 1
}

agent_loaded() {
  command -v launchctl >/dev/null 2>&1 || return 1
  launchctl list "$1" >/dev/null 2>&1
}

refuse_while_running() {
  local unit label dir pidfile pid cmd
  for unit in "$OLDER.service" "$FROM.service" "$TO.service"; do
    if service_active "$unit"; then
      die "$unit is active. Stop the server first (systemctl --user stop $unit), then re-run."
    fi
  done
  for label in "$LABEL_FROM" "$LABEL_TO"; do
    if agent_running "$label"; then
      die "the launchd job $label is running. Stop it first (launchctl bootout gui/$(id -u)/$label), then re-run."
    fi
  done
  for dir in "$OLD" "$NEW"; do
    for pidfile in "$dir/$FROM.pid" "$dir/$TO.pid" "$dir/$OLDER.pid"; do
      [ -f "$pidfile" ] || continue
      pid="$(tr -dc '0-9' <"$pidfile" 2>/dev/null || true)"
      [ -n "$pid" ] || continue
      kill -0 "$pid" 2>/dev/null || continue
      # A recycled pid is not a server: only an Erlang VM counts. Without
      # /proc (macOS) a live pid is taken at its word.
      [ -r "/proc/$pid/cmdline" ] || die "$pidfile names a live process (pid $pid), assumed to be a live server. Stop it, then re-run."
      cmd="$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null || true)"
      case "$cmd" in
        *beam* | *erlexec* | *"$FROM"* | *"$TO"* | *"$OLDER"*)
          die "$pidfile names a live server process (pid $pid). Stop it, then re-run."
          ;;
      esac
    done
  done
}

# Where the data home is right now: the new home once moved, else the old one.
data_dir() {
  if [ -d "$NEW" ] && [ ! -L "$NEW" ]; then
    printf '%s' "$NEW"
  elif [ -d "$OLD" ] && [ ! -L "$OLD" ]; then
    printf '%s' "$OLD"
  fi
}

recorded_checkout() {
  local f
  for f in "$CONFIG_HOME/$TO/home" "$CONFIG_HOME/$FROM/home"; do
    if [ -f "$f" ]; then
      tr -d '\n' <"$f"
      return 0
    fi
  done
}

preflight_migrate() {
  if [ -d "$HOME/.$OLDER" ] && [ ! -L "$HOME/.$OLDER" ]; then
    die "~/.$OLDER is still a real directory: this host never finished the Arbiter -> $FROM_TITLE move. Run scripts/migrate-from-arbiter.sh first, then re-run this script."
  fi
  if [ -L "$OLD" ]; then
    case "$(readlink "$OLD")" in
      ".$TO" | "$NEW" | "$NEW/") ;;
      *) die "$OLD is a symlink to somewhere else ($(readlink "$OLD")); resolve it by hand." ;;
    esac
  elif [ -d "$OLD" ] && [ -e "$NEW" ]; then
    die "both $OLD and $NEW exist. Decide which one is the live data home, merge or move the other aside, then re-run."
  fi
  local d
  d="$(data_dir)"
  if [ -n "$d" ] && [ -f "$d/$FROM.env" ] && [ -f "$d/$TO.env" ]; then
    die "both $d/$FROM.env and $d/$TO.env exist; merge them by hand into $TO.env, delete $FROM.env, then re-run."
  fi
}

# ---- 2. data home -----------------------------------------------------------------

move_data_home() {
  [ -L "$OLD" ] && return 0
  [ -d "$OLD" ] || return 0
  if dry; then
    note "would move $OLD -> $NEW and leave $OLD as a symlink to it"
  else
    mv "$OLD" "$NEW"
    ln -s ".$TO" "$OLD"
    note "moved $OLD -> $NEW (compat symlink left at $OLD)"
  fi
}

# repoint_links FROM_DIR TO_DIR: absolute links under the data home that point
# into FROM_DIR now point into TO_DIR.
repoint_links() {
  local from="$1" to="$2" dir link target
  dir="$(data_dir)"
  [ -n "$dir" ] || return 0
  for link in "$dir"/* "$dir"/releases/*; do
    [ -L "$link" ] || continue
    target="$(readlink "$link")"
    case "$target" in
      "$from"/*)
        if dry; then
          note "would repoint ${link#"$dir"/} -> $to/${target#"$from"/}"
        else
          ln -sfn "$to/${target#"$from"/}" "$link"
          note "repointed ${link#"$dir"/} -> $to/${target#"$from"/}"
        fi
        ;;
    esac
  done
}

# rename_logs DIR FROM_NAME TO_NAME
rename_logs() {
  local log="$1/log" from="$2" to="$3" f base
  [ -d "$log" ] || return 0
  for f in "$log/$from.log" "$log/$from.log".*; do
    [ -e "$f" ] || continue
    case "$f" in *"$PARK" | *"$SETASIDE") continue ;; esac
    base="$to.log${f##*/"$from".log}"
    [ -e "$log/$base" ] && continue
    if dry; then
      note "would rename log/${f##*/} -> log/$base"
    else
      mv "$f" "$log/$base"
      note "renamed log/${f##*/} -> log/$base"
    fi
  done
}

# rewrite_in_place FILE: apply `transform` to a non-secret file, keeping the
# original as FILE.pre-archeto. Only touches it when the result differs.
rewrite_in_place() {
  local file="$1" tmp
  [ -f "$file" ] || return 0
  tmp="$(mktemp "$file.XXXXXX")"
  transform "$file" >"$tmp"
  if cmp -s "$file" "$tmp"; then
    rm -f "$tmp"
  elif dry; then
    rm -f "$tmp"
    note "would rewrite $file"
  else
    [ -e "$file$PARK" ] || cp -p "$file" "$file$PARK"
    cat "$tmp" >"$file"
    rm -f "$tmp"
    note "rewrote $file (original: ${file##*/}$PARK)"
  fi
}

# ---- 3. env file ------------------------------------------------------------------

# rewrite_env_file FILE: keys + paths in place, keeping the first-ever version as
# FILE.pre-migrate (same mode, 0600). The file keeps its inode and mode.
rewrite_env_file() {
  local file="$1" tmp
  tmp="$(mktemp "$file.XXXXXX")"
  chmod 600 "$tmp"
  transform "$file" >"$tmp"
  if cmp -s "$file" "$tmp"; then
    rm -f "$tmp"
    return 0
  fi
  if dry; then
    rm -f "$tmp"
    note "would rewrite keys/paths in $file"
    return 0
  fi
  [ -e "$file.pre-migrate" ] || cp -p "$file" "$file.pre-migrate"
  cat "$tmp" >"$file"
  rm -f "$tmp"
  note "rewrote keys/paths in $file (original: ${file##*/}.pre-migrate)"
}

# rename_env DIR FROM_NAME TO_NAME
rename_env() {
  local dir="$1" from="$2" to="$3"
  [ -f "$dir/$from" ] || return 0
  [ -e "$dir/$to" ] && die "both $dir/$from and $dir/$to exist; merge them by hand, then re-run."
  if dry; then
    note "would rename $dir/$from -> $to"
  else
    mv "$dir/$from" "$dir/$to"
    note "renamed $dir/$from -> $to"
  fi
}

migrate_env_file() {
  local dir file
  dir="$(data_dir)"
  [ -n "$dir" ] || return 0
  rename_env "$dir" "$FROM.env" "$TO.env"
  file="$dir/$TO.env"
  dry && [ -f "$dir/$FROM.env" ] && file="$dir/$FROM.env"
  [ -f "$file" ] || return 0
  rewrite_env_file "$file"

  # A cloak line is never rewritten, so one that names the old home keeps
  # naming it: it resolves through the compat symlink. Say so.
  local line
  while IFS= read -r line; do
    say "  note: left untouched (a cloak-key line is never rewritten): ${line%%=*} names $OLD;"
    say "        it resolves through the $OLD symlink. Keep the symlink, or point it at $NEW by hand."
  done < <(grep -E "_CLOAK_KEY[A-Z_]*=.*(\\.$FROM)(/|$)" "$file" 2>/dev/null || true)
}

# ---- 4. systemd units and the launchd agent ---------------------------------------

UNITS_TOUCHED=0

# transform_unit SRC DST: write DST from SRC, unless DST exists.
transform_unit() {
  local src="$1" dst="$2"
  [ -f "$src" ] || return 0
  [ -e "$dst" ] && return 0
  if dry; then
    note "would write $dst (from ${src##*/})"
  else
    mkdir -p "$(dirname "$dst")"
    transform "$src" >"$dst"
    note "wrote $dst"
    UNITS_TOUCHED=1
  fi
}

# park PATH SUFFIX: move PATH aside as PATH<SUFFIX>.
park() {
  local path="$1" suffix="$2"
  [ -e "$path" ] || [ -L "$path" ] || return 0
  if dry; then
    note "would move ${path##*/} aside as ${path##*/}$suffix"
  else
    rm -rf "$path$suffix"
    mv "$path" "$path$suffix"
    note "moved ${path##*/} -> ${path##*/}$suffix"
    UNITS_TOUCHED=1
  fi
}

# restore PATH SUFFIX: the reverse of park, unless PATH is back already.
restore() {
  local path="$1" suffix="$2"
  [ -e "$path$suffix" ] || return 0
  [ -e "$path" ] && return 0
  if dry; then
    note "would restore ${path##*/} from ${path##*/}$suffix"
  else
    mv "$path$suffix" "$path"
    note "restored ${path##*/}"
    UNITS_TOUCHED=1
  fi
}

have_systemctl() { command -v systemctl >/dev/null 2>&1; }

sysctl_user() {
  # sysctl_user ARGS...: best effort; a refusal is recorded for the summary.
  if ! systemctl --user "$@" >/dev/null 2>&1; then
    SYSTEMD_TODO="${SYSTEMD_TODO:+$SYSTEMD_TODO; }systemctl --user $*"
  fi
}

# Every EnvironmentFile= in UNIT (+ drop-ins) must exist: a leading `-` makes
# systemd skip a missing file silently, and the server would boot with no env.
check_environment_files() {
  local unit="$1" f line path
  for f in "$UNITS/$unit" "$UNITS/$unit.d"/*.conf; do
    [ -f "$f" ] || continue
    while IFS= read -r line; do
      case "$line" in EnvironmentFile=*) ;; *) continue ;; esac
      path="${line#EnvironmentFile=}"
      path="${path#-}"
      path="${path//%h/$HOME}"
      [ -e "$path" ] || die "EnvironmentFile= in $f names a file that does not exist: $path (systemd would ignore it and start the server with no env)"
    done <"$f"
  done
}

# switch_units FROM_NAME TO_NAME DIRECTION: the systemd half of a migration
# (DIRECTION=forward) or of a rollback (DIRECTION=back).
switch_units() {
  local from="$1" to="$2" direction="$3" was_enabled=0 timer_was_there=0 conf
  if [ ! -f "$UNITS/$from.service" ] && [ ! -d "$UNITS/$from.service.d" ] &&
    [ ! -f "$UNITS/$from-logrotate.timer" ] && [ ! -f "$UNITS/$from-logrotate.service" ]; then
    return 0
  fi
  if have_systemctl && systemctl --user is-enabled --quiet "$from.service" 2>/dev/null; then
    was_enabled=1
  fi

  if [ "$direction" = forward ]; then
    transform_unit "$UNITS/$from.service" "$UNITS/$to.service"
    for conf in "$UNITS/$from.service.d"/*.conf; do
      [ -f "$conf" ] || continue
      transform_unit "$conf" "$UNITS/$to.service.d/${conf##*/}"
    done
  fi

  if [ -f "$UNITS/$from.service" ]; then
    # Disable before the file moves, or systemctl no longer finds the unit.
    if dry; then
      note "would disable $from.service"
    elif have_systemctl; then
      sysctl_user disable "$from.service"
      note "disabled $from.service"
    fi
  fi

  if [ -f "$UNITS/$from-logrotate.timer" ]; then
    timer_was_there=1
    if [ "$direction" = forward ]; then
      transform_unit "$UNITS/$from-logrotate.service" "$UNITS/$to-logrotate.service"
      transform_unit "$UNITS/$from-logrotate.timer" "$UNITS/$to-logrotate.timer"
    fi
    if ! dry && have_systemctl; then
      systemctl --user disable --now "$from-logrotate.timer" >/dev/null 2>&1 || true
    fi
  fi

  if [ "$direction" = forward ]; then
    for conf in "$from.service" "$from.service.d" "$from-logrotate.service" "$from-logrotate.timer"; do
      park "$UNITS/$conf" "$PARK"
    done
  else
    for conf in "$from.service" "$from.service.d" "$from-logrotate.service" "$from-logrotate.timer"; do
      park "$UNITS/$conf" "$SETASIDE"
    done
    for conf in "$to.service" "$to.service.d" "$to-logrotate.service" "$to-logrotate.timer"; do
      restore "$UNITS/$conf" "$PARK"
    done
  fi

  if ! dry && [ -f "$UNITS/$to.service" ]; then
    check_environment_files "$to.service"
  fi

  if ! dry && [ "$UNITS_TOUCHED" = 1 ] && have_systemctl; then
    sysctl_user daemon-reload
    if [ -f "$UNITS/$to.service" ] && [ "$was_enabled" = 1 ]; then
      sysctl_user enable "$to.service"
      note "enabled $to.service (not started)"
    fi
    if [ "$timer_was_there" = 1 ] && [ -f "$UNITS/$to-logrotate.timer" ]; then
      systemctl --user enable --now "$to-logrotate.timer" >/dev/null 2>&1 || true
    fi
  fi
  if [ -f "$UNITS/$to.service" ] || dry; then
    STARTS="${STARTS}  systemctl --user start $to.service"$'\n'
  fi
}

warn_system_units() {
  local unit="$1" sys
  for sys in "/etc/systemd/system/$unit" "/etc/systemd/user/$unit"; do
    if [ -f "$sys" ]; then
      say "  warning: $sys is a system-wide unit; this script does not use sudo. Stop and disable it,"
      say "           then reinstall with \`archeto install service --system\`."
    fi
  done
}

# switch_agent FROM_LABEL TO_LABEL DIRECTION: the LaunchAgent (macOS) half.
switch_agent() {
  local from="$1" to="$2" direction="$3" uid
  local src="$AGENTS/$from.plist" dst="$AGENTS/$to.plist"
  [ -f "$src" ] || return 0
  uid="$(id -u)"
  if [ "$direction" = forward ]; then
    if [ ! -e "$dst" ]; then
      if dry; then
        note "would write $dst (from ${src##*/})"
      else
        transform "$src" >"$dst"
        note "wrote $dst"
      fi
    fi
  fi
  if agent_loaded "$from"; then
    if dry; then
      note "would unload the launchd job $from"
    else
      launchctl bootout "gui/$uid/$from" >/dev/null 2>&1 || true
      note "unloaded the launchd job $from"
    fi
  fi
  if [ "$direction" = forward ]; then
    park "$src" "$PARK"
  else
    park "$src" "$SETASIDE"
    restore "$dst" "$PARK"
  fi
  if [ -f "$dst" ] || dry; then
    STARTS="${STARTS}  launchctl bootstrap gui/$uid $dst"$'\n'
  fi
}

warn_daemon() {
  local label="$1"
  if [ -f "/Library/LaunchDaemons/$label.plist" ]; then
    say "  warning: /Library/LaunchDaemons/$label.plist is a system-wide LaunchDaemon; this script does"
    say "           not use sudo. Stop it, then reinstall with \`sudo archeto install service --system\`"
    say "           (it keeps the service user _$FROM while that user's home exists)."
  fi
}

# ---- 5. config dir, checkout, worker logins ---------------------------------------

# move_dir_with_link PARENT FROM_NAME TO_NAME: PARENT/FROM_NAME -> PARENT/TO_NAME,
# leaving a relative link at the old name.
move_dir_with_link() {
  local parent="$1" from="$2" to="$3"
  [ -d "$parent/$from" ] && [ ! -L "$parent/$from" ] || return 0
  if [ -e "$parent/$to" ]; then
    say "  keeping $parent/$from: $parent/$to exists too (merge by hand if you need both)"
    return 0
  fi
  if dry; then
    note "would move $parent/$from -> $to (link left behind)"
  else
    mv "$parent/$from" "$parent/$to"
    ln -s "$to" "$parent/$from"
    note "moved $parent/$from -> $to (link left behind)"
  fi
}

# unmove_dir_with_link PARENT FROM_NAME TO_NAME: the reverse.
unmove_dir_with_link() {
  local parent="$1" from="$2" to="$3"
  [ -L "$parent/$from" ] || return 0
  [ "$(readlink "$parent/$from")" = "$to" ] || return 0
  [ -d "$parent/$to" ] || return 0
  if dry; then
    note "would move $parent/$to back to $from"
  else
    rm "$parent/$from"
    mv "$parent/$to" "$parent/$from"
    note "moved $parent/$to back to $from"
  fi
}

migrate_checkout() {
  local checkout
  checkout="$(recorded_checkout || true)"
  [ -n "$checkout" ] && [ -d "$checkout" ] || return 0
  rename_env "$checkout" ".$FROM.env" ".$TO.env"
  local env="$checkout/.$TO.env"
  dry && [ -f "$checkout/.$FROM.env" ] && env="$checkout/.$FROM.env"
  [ -f "$env" ] && rewrite_env_file "$env"
  # A launcher an R5 `install service` wrote already tries .$TO.env first (and
  # .$FROM.env after it): leave it be.
  if [ -f "$checkout/.run-server.sh" ] && grep -q "\\.$FROM\\.env" "$checkout/.run-server.sh" &&
    ! grep -q "\\.$TO\\.env" "$checkout/.run-server.sh"; then
    rewrite_in_place "$checkout/.run-server.sh"
  fi
}

# Any worker scope still running? (They live outside the server's unit, so
# stopping the unit does not stop them.)
workers_running() {
  have_systemctl || return 1
  [ -n "$(systemctl --user list-units --state=active --plain --no-legend 'arb-run-*' 2>/dev/null)" ]
}

migrate_worker_logins() {
  local base="$CACHE_HOME/$OLDER" d name
  [ -d "$base" ] || return 0
  local any=0
  for d in "$base"/worker-*; do
    if [ -d "$d" ] && [ ! -L "$d" ]; then any=1; fi
  done
  [ "$any" = 1 ] || return 0
  if workers_running; then
    say "  skipped: a worker run is still active, so its login dir under $base stays put."
    say "           Re-run this script once no worker is running to move them to $CACHE_HOME/$TO/."
    return 0
  fi
  if ! dry; then mkdir -p "$CACHE_HOME/$TO"; fi
  for d in "$base"/worker-*; do
    [ -d "$d" ] && [ ! -L "$d" ] || continue
    name="${d##*/}"
    if [ -e "$CACHE_HOME/$TO/$name" ]; then
      say "  keeping $d: $CACHE_HOME/$TO/$name exists too"
      continue
    fi
    if dry; then
      note "would move $d -> $CACHE_HOME/$TO/$name (link left behind)"
    else
      mv "$d" "$CACHE_HOME/$TO/$name"
      ln -s "../$TO/$name" "$d"
      note "moved $d -> $CACHE_HOME/$TO/$name (link left behind)"
    fi
  done
}

unmigrate_worker_logins() {
  local base="$CACHE_HOME/$OLDER" d name
  [ -d "$base" ] || return 0
  for d in "$base"/worker-*; do
    [ -L "$d" ] || continue
    name="${d##*/}"
    [ "$(readlink "$d")" = "../$TO/$name" ] || continue
    [ -d "$CACHE_HOME/$TO/$name" ] || continue
    if dry; then
      note "would move $CACHE_HOME/$TO/$name back to $d"
    else
      rm "$d"
      mv "$CACHE_HOME/$TO/$name" "$d"
      note "moved $CACHE_HOME/$TO/$name back to $d"
    fi
  done
  dry || rmdir "$CACHE_HOME/$TO" 2>/dev/null || true
}

# ---- 6. sessions ------------------------------------------------------------------

sha12() {
  if command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1" | sha256sum | cut -c1-12
  elif command -v shasum >/dev/null 2>&1; then
    printf '%s' "$1" | shasum -a 256 | cut -c1-12
  fi
}

# Archeto.Sessions.Naming names the server's heartbeat after the data-home path,
# and a running session's watchdog keeps reading the name it was given. Link the
# new name to the old file (same inode), so the restarted server's touches feed
# both.
link_session_heartbeats() {
  local old_hash new_hash dir
  old_hash="$(sha12 "$OLD")"
  new_hash="$(sha12 "$NEW")"
  [ -n "$old_hash" ] && [ -n "$new_hash" ] || return 0
  for dir in "${XDG_RUNTIME_DIR:-/nonexistent}/$OLDER" /tmp/arb-*/sessions; do
    [ -f "$dir/heartbeat-$old_hash" ] || continue
    [ -e "$dir/heartbeat-$new_hash" ] && continue
    if dry; then
      note "would link $dir/heartbeat-$new_hash to the running sessions' heartbeat"
    else
      ln "$dir/heartbeat-$old_hash" "$dir/heartbeat-$new_hash" 2>/dev/null || continue
      note "linked $dir/heartbeat-$new_hash to the running sessions' heartbeat"
    fi
  done
}

# ---- migrate -----------------------------------------------------------------------

migrate() {
  preflight_migrate

  local had_old=0
  { [ -e "$OLD" ] || [ -e "$UNITS/$FROM.service" ] || [ -d "$CONFIG_HOME/$FROM" ] ||
    [ -f "$AGENTS/$LABEL_FROM.plist" ]; } && had_old=1

  dry && say "dry run: nothing will be changed"

  # The key plan is computed once, before any of its inputs is rewritten.
  local dir checkout
  dir="$(data_dir)"
  checkout="$(recorded_checkout || true)"
  compute_plan "$dir/$FROM.env" "$dir/$TO.env" \
    "$UNITS/$FROM.service" "$UNITS/$FROM.service.d"/*.conf \
    "$UNITS/$TO.service" "$UNITS/$TO.service.d"/*.conf \
    "$AGENTS/$LABEL_FROM.plist" "$AGENTS/$LABEL_TO.plist" \
    "${checkout:-/nonexistent}/.$FROM.env" "${checkout:-/nonexistent}/.$TO.env"
  if [ -n "$PLAN_SKIPPED" ]; then
    say "  note: left these keys under their current names (set in a multi-assignment"
    say "        Environment= line, or empty): $PLAN_SKIPPED"
  fi

  move_data_home
  repoint_links "$OLD" "$NEW"
  dir="$(data_dir)"
  if [ -n "$dir" ]; then
    rename_logs "$dir" "$FROM" "$TO"
    rewrite_in_place "$dir/log/logrotate.conf"
    rewrite_in_place "$dir/launchd-run.sh"
  fi
  migrate_env_file
  switch_units "$FROM" "$TO" forward
  warn_system_units "$FROM.service"
  switch_agent "$LABEL_FROM" "$LABEL_TO" forward
  warn_daemon "$LABEL_FROM"
  move_dir_with_link "$CONFIG_HOME" "$FROM" "$TO"
  migrate_checkout
  migrate_worker_logins
  link_session_heartbeats

  if [ "$CHANGED" = 0 ]; then
    if [ "$had_old" = 1 ] || [ -d "$NEW" ]; then
      say "already migrated: $NEW is the data home and no $FROM_TITLE files remain."
    else
      say "nothing to migrate: no ~/.$FROM install found on this host."
    fi
    return 0
  fi
  if dry; then
    say "dry run complete: nothing was changed."
    return 0
  fi

  say ""
  say "Migration complete. Next:"
  if [ -n "$SYSTEMD_TODO" ]; then
    say "systemd did not accept every call; run these yourself first:"
    say "  $SYSTEMD_TODO"
  fi
  [ -n "$STARTS" ] && printf '%s' "$STARTS"
  say "  archeto doctor                        # data home, unit and server must agree"
  say "  archeto install mcp --migrate         # MCP configs and .claude allowlists -> archeto"
  say "  then dispatch a ticket per provider and check a remote node joins."
  say "Update shell profiles and scripts that export WARDMAST_* / ARB_DATA_HOME or name ~/.$FROM."
  say "Rollback: scripts/migrate-to-archeto.sh --rollback (stop the server first)."
  say "Once the server has been healthy for a while you may delete $NEW/$TO.env.pre-migrate and"
  say "  the *$PARK files; keep the ~/.$FROM link while anything still names it."
}

# ---- rollback ----------------------------------------------------------------------

# rollback_env DIR FROM_NAME TO_NAME: TO_NAME goes back to FROM_NAME; the
# original comes back from TO_NAME.pre-migrate when there is one, and the
# current TO_NAME is set aside (it may carry edits made since the migration).
rollback_env() {
  local dir="$1" from="$2" to="$3"
  [ -f "$dir/$to" ] || return 0
  [ -e "$dir/$from" ] && die "both $dir/$from and $dir/$to exist; merge them by hand, then re-run."
  if [ -f "$dir/$to.pre-migrate" ]; then
    if dry; then
      note "would restore $dir/$from from $to.pre-migrate (setting $to aside as $to$SETASIDE)"
    else
      rm -f "$dir/$to$SETASIDE"
      mv "$dir/$to" "$dir/$to$SETASIDE"
      mv "$dir/$to.pre-migrate" "$dir/$from"
      note "restored $dir/$from from $to.pre-migrate ($to set aside as $to$SETASIDE)"
    fi
  elif dry; then
    note "would rename $dir/$to -> $from"
  else
    mv "$dir/$to" "$dir/$from"
    note "renamed $dir/$to -> $from"
  fi
}

# unrewrite FILE: put back FILE.pre-archeto (the forward run's backup).
unrewrite() {
  local file="$1"
  [ -f "$file$PARK" ] || return 0
  if dry; then
    note "would restore $file from ${file##*/}$PARK"
  else
    mv "$file$PARK" "$file"
    note "restored $file"
  fi
}

rollback() {
  if [ -d "$OLD" ] && [ ! -L "$OLD" ] && [ -d "$NEW" ] && [ ! -L "$NEW" ]; then
    die "both $OLD and $NEW are real directories; resolve by hand before rolling back."
  fi
  if [ -L "$OLD" ]; then
    case "$(readlink "$OLD")" in
      ".$TO" | "$NEW" | "$NEW/") ;;
      *) die "$OLD is a symlink to somewhere else ($(readlink "$OLD")); resolve it by hand." ;;
    esac
  fi

  dry && say "dry run: nothing will be changed"

  local checkout dir
  checkout="$(recorded_checkout || true)"

  # The reverse order of the migration, except that the data home's own files
  # come back first: the restored unit's EnvironmentFile= must already exist
  # (through the ~/.wardmast link) when it is checked.
  dir="$(data_dir)"
  if [ -n "$dir" ]; then
    unrewrite "$dir/launchd-run.sh"
    unrewrite "$dir/log/logrotate.conf"
    rename_logs "$dir" "$TO" "$FROM"
    rollback_env "$dir" "$FROM.env" "$TO.env"
  fi
  unmigrate_worker_logins
  if [ -n "$checkout" ] && [ -d "$checkout" ]; then
    rollback_env "$checkout" ".$FROM.env" ".$TO.env"
    unrewrite "$checkout/.run-server.sh"
  fi
  unmove_dir_with_link "$CONFIG_HOME" "$FROM" "$TO"
  switch_agent "$LABEL_TO" "$LABEL_FROM" back
  switch_units "$TO" "$FROM" back

  if [ -L "$OLD" ] && [ -d "$NEW" ]; then
    repoint_links "$NEW" "$OLD"
    if dry; then
      note "would move $NEW -> $OLD (replacing the $OLD link)"
    else
      rm "$OLD"
      mv "$NEW" "$OLD"
      note "moved $NEW -> $OLD"
    fi
  fi

  if [ "$CHANGED" = 0 ]; then
    say "nothing to roll back: no $TO_TITLE footprint from this script on this host."
    return 0
  fi
  if dry; then
    say "dry run complete: nothing was changed."
    return 0
  fi

  say ""
  say "Rollback complete. Next:"
  if [ -n "$SYSTEMD_TODO" ]; then
    say "systemd did not accept every call; run these yourself first:"
    say "  $SYSTEMD_TODO"
  fi
  [ -n "$STARTS" ] && printf '%s' "$STARTS"
  say "  archeto doctor"
  say "The $TO_TITLE files are set aside as *$SETASIDE; delete them once you are done."
}

refuse_while_running
if [ "$MODE" = rollback ]; then
  rollback
else
  migrate
fi
