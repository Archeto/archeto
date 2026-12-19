#!/usr/bin/env bash
#
# Write the legacy-named twins of the desktop installers (ARC-R7).
#
# The desktop jobs build every installer as `Archeto-<version>-*` (.dmg, .deb,
# .AppImage, each with a .sha256). For the shim window (docs/rename/archeto.md,
# until R8) the same bytes are also published as `Wardmast-<version>-*`, because an
# install.sh, Homebrew cask or download page from before the rename looks for that
# name, and an existing install's update instructions print it.
#
#   scripts/release-desktop-legacy-names.sh FILE...
#
# Each FILE must be named Archeto-<rest> and is copied (mode kept) to Wardmast-<rest>
# next to it. A sibling FILE.sha256 is copied too, with the file name inside it
# rewritten, so `sha256sum -c` passes on both spellings. Prints the paths it wrote.
set -euo pipefail

die() { printf 'release-desktop-legacy-names.sh: %s\n' "$*" >&2; exit 1; }

[ $# -gt 0 ] || die "no files given"

for file in "$@"; do
  dir="$(dirname -- "$file")"
  base="$(basename -- "$file")"
  case "$base" in
    Archeto-*) ;;
    *) die "${file} is not named Archeto-*" ;;
  esac
  [ -f "$file" ] || die "${file} not found"
  legacy="Wardmast-${base#Archeto-}"
  cp -p -- "$file" "${dir}/${legacy}"
  printf '%s\n' "${dir}/${legacy}"
  if [ -f "${file}.sha256" ]; then
    # `<hex>  <name>`: keep the digest, name the legacy file.
    awk -v n="$legacy" 'NR==1 {print $1 "  " n}' "${file}.sha256" > "${dir}/${legacy}.sha256"
    printf '%s\n' "${dir}/${legacy}.sha256"
  fi
done
