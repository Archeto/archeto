#!/usr/bin/env bash
# The scripted product rename (docs/rename/archeto.md, R2 "internals").
#
#   scripts/rename/rehearse.sh [--surface | --rules FILE] [--check] [--report FILE]
#                              [--no-format] [--root DIR] [--from NAME]
#                              [--allow-dirty] [--force] [TO]
#
# Renames the umbrella apps, OTP apps, modules, Mix tasks, the release and its
# tarball root from Wardmast (or --from) to TO (default Archeto), by the rule
# table in scripts/rename/rules.tsv: moves apps/wardmast* and the source paths
# under them, rewrites the identifiers line by line, fixes "a" -> "an" in front
# of a renamed name, then runs `mix format` (the new name is shorter, so some
# lines re-flow). It prints a fallout report: what moved, what each rule
# rewrote, the a/an fixes and every old-name occurrence that is left, by shape
# (operator-visible names, prose, the documented exclusions).
#
# It is idempotent: on an already renamed tree it changes nothing. --check
# proves that without touching anything (exit 0: nothing to rename, exit 1:
# something would change, listed in the report); the guard test runs the same
# check on every CI run.
#
# Two rule tables drive it. The default, rules.tsv, is the internals rename (R2:
# apps, OTP apps, modules, the release). `--surface` selects surface.tsv, the
# rename of what a person reads (R3: the display name in the UI, README, docs and
# CLI help, and the `ward` command). `--rules FILE` runs any other table.
#
# Run it from a clean checkout and commit the result as its own commit, so a
# reviewer can re-run it on the parent and diff. Never run it in a checkout a
# live `mix phx.server` is serving (the dogfood primary, which has
# .run-server.sh): moving apps/ under the code reloader takes the server down.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../.." && pwd)"
from="Wardmast"
to="Archeto"
check=0
format=1
allow_dirty=0
force=0
report=""
rules="$here/rules.tsv"

usage() {
  sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case "$1" in
    --check) check=1 ;;
    --no-format) format=0 ;;
    --surface) rules="$here/surface.tsv" ;;
    --rules)
      [ $# -ge 2 ] || { echo "rehearse.sh: --rules needs a file" >&2; exit 2; }
      rules="$2"
      shift
      ;;
    --rules=*) rules="${1#--rules=}" ;;
    --allow-dirty) allow_dirty=1 ;;
    --force) force=1 ;;
    --report)
      [ $# -ge 2 ] || { echo "rehearse.sh: --report needs a file" >&2; exit 2; }
      report="$2"
      shift
      ;;
    --report=*) report="${1#--report=}" ;;
    --root)
      [ $# -ge 2 ] || { echo "rehearse.sh: --root needs a directory" >&2; exit 2; }
      root="$2"
      shift
      ;;
    --root=*) root="${1#--root=}" ;;
    --from)
      [ $# -ge 2 ] || { echo "rehearse.sh: --from needs a name" >&2; exit 2; }
      from="$2"
      shift
      ;;
    --from=*) from="${1#--from=}" ;;
    -h | --help)
      usage
      exit 0
      ;;
    -*)
      echo "rehearse.sh: unknown option $1" >&2
      usage >&2
      exit 2
      ;;
    *) to="$1" ;;
  esac
  shift
done

command -v perl >/dev/null 2>&1 || { echo "rehearse.sh: perl is required" >&2; exit 2; }
root="$(cd "$root" && git rev-parse --show-toplevel 2>/dev/null)" ||
  { echo "rehearse.sh: $root is not inside a git checkout" >&2; exit 2; }

args=(--from "$from" --to "$to" --root "$root" --rules "$rules")
[ -n "$report" ] && args+=(--report "$report")

if [ "$check" = 1 ]; then
  exec perl "$here/rename.pl" --check "${args[@]}"
fi

if [ -e "$root/.run-server.sh" ] && [ "$force" != 1 ]; then
  echo "rehearse.sh: $root has .run-server.sh, so a live server may run from it;" >&2
  echo "  renaming apps/ under its code reloader takes it down. Use a worktree (or --force)." >&2
  exit 2
fi

if [ "$allow_dirty" != 1 ] && [ -n "$(git -C "$root" status --porcelain --untracked-files=normal)" ]; then
  echo "rehearse.sh: $root has uncommitted changes; commit or stash them first" >&2
  echo "  (the rename has to be its own commit to be reviewable), or pass --allow-dirty." >&2
  exit 2
fi

perl "$here/rename.pl" "${args[@]}"

# Ignored files (build output, node_modules) are not moved; say where they are.
old="$(printf '%s' "$from" | tr '[:upper:]' '[:lower:]')"
for d in "$root/apps/$old" "$root/apps/$old"_*; do
  if [ -d "$d" ]; then
    echo "note: ${d#"$root"/} is left holding ignored files only (build output, node_modules);" \
      "delete it, or move what you still need" >&2
  fi
done

if [ "$format" = 1 ]; then
  if ! command -v mix >/dev/null 2>&1; then
    echo "rehearse.sh: mix not found; run \`mix format\` before committing (or pass --no-format)" >&2
    exit 1
  fi
  echo "Running mix format ..."
  (cd "$root" && mix format)
fi
