#!/usr/bin/env bash
#
# Write the legacy-named twins of release assets (bd-6e5shj, ARC-R4).
#
# The release workflow builds every asset under its canonical `archeto-<tag>-*`
# name. For the shim window (docs/rename/archeto.md, until R8) the same bytes are
# also published under the names older CLIs/servers/install.sh look for:
# `arbiter-<tag>-*` (tarballs, checksums, SBOM, migrations manifest, update
# manifest) and `wardmast-<tag>-*` (update manifest, FIPS tarball).
#
#   scripts/release-legacy-names.sh --tag v1.2.3 --prefix arbiter [--prefix wardmast] FILE...
#
# Each FILE must be named archeto-<tag>-<rest>. For each --prefix the file is
# copied to <prefix>-<tag>-<rest> next to it. A sibling FILE.sha256 is copied too,
# with the file name inside it rewritten, so `sha256sum -c` passes on both
# spellings. Prints the paths it wrote, one per line.
set -euo pipefail

die() { printf 'release-legacy-names.sh: %s\n' "$*" >&2; exit 1; }

TAG=""
PREFIXES=()
FILES=()
while [ $# -gt 0 ]; do
  case "$1" in
    --tag) [ $# -ge 2 ] || die "--tag needs a value"; TAG="$2"; shift 2 ;;
    --prefix) [ $# -ge 2 ] || die "--prefix needs a value"; PREFIXES+=("$2"); shift 2 ;;
    -*) die "unknown argument: $1" ;;
    *) FILES+=("$1"); shift ;;
  esac
done

[ -n "$TAG" ] || die "--tag is required"
[ "${#PREFIXES[@]}" -gt 0 ] || die "at least one --prefix is required"
[ "${#FILES[@]}" -gt 0 ] || die "no files given"

for file in "${FILES[@]}"; do
  dir="$(dirname -- "$file")"
  base="$(basename -- "$file")"
  case "$base" in
    "archeto-${TAG}-"*) ;;
    *) die "${file} is not named archeto-${TAG}-*" ;;
  esac
  [ -f "$file" ] || die "${file} not found"
  rest="${base#archeto-"${TAG}"-}"
  for prefix in "${PREFIXES[@]}"; do
    legacy="${prefix}-${TAG}-${rest}"
    cp -f -- "$file" "${dir}/${legacy}"
    printf '%s\n' "${dir}/${legacy}"
    if [ -f "${file}.sha256" ]; then
      # `<hex>  <name>`: keep the digest, name the legacy file.
      awk -v n="$legacy" 'NR==1 {print $1 "  " n}' "${file}.sha256" > "${dir}/${legacy}.sha256"
      printf '%s\n' "${dir}/${legacy}.sha256"
    fi
  done
done
