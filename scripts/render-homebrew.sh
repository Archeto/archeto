#!/usr/bin/env bash
#
# Render the Homebrew cask (desktop .dmg) and formula (`ward` CLI) from the
# templates in packaging/homebrew/ using a release's real version and digests
# (bd-dvonlz, PKG 30). Called by release.yml; also usable by hand.
#
#   scripts/render-homebrew.sh <tag> <dmg-file-name> <dmg-sha256> <ward-sha256> <out-dir> [owner/repo]
#
# Writes <out-dir>/wardmast.rb (cask) and <out-dir>/ward.rb (formula). Refuses
# a malformed tag or digest, and fails if any @PLACEHOLDER@ is left over.
set -euo pipefail

[ $# -ge 5 ] || { echo "usage: $0 <tag> <dmg-name> <dmg-sha256> <ward-sha256> <out-dir> [owner/repo]" >&2; exit 2; }
tag="$1"; dmg="$2"; dmg_sha="$3"; ward_sha="$4"; out="$5"; repo="${6:-wardmast/wardmast}"
here="$(cd "$(dirname "$0")/.." && pwd)/packaging/homebrew"

[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([-.+][0-9A-Za-z.-]+)?$ ]] || { echo "bad tag: $tag" >&2; exit 1; }
[[ "$dmg" =~ ^Wardmast-[0-9A-Za-z.+-]+-macos-arm64[A-Za-z-]*\.dmg$ ]] || { echo "bad dmg name: $dmg" >&2; exit 1; }
[[ "$dmg_sha" =~ ^[0-9a-f]{64}$ ]] || { echo "bad dmg sha256" >&2; exit 1; }
[[ "$ward_sha" =~ ^[0-9a-f]{64}$ ]] || { echo "bad ward sha256" >&2; exit 1; }
[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || { echo "bad repo: $repo" >&2; exit 1; }

mkdir -p "$out"
render() {
  sed -e "s|@VERSION@|${tag#v}|g" -e "s|@TAG@|${tag}|g" -e "s|@REPO@|${repo}|g" \
    -e "s|@DMG_NAME@|${dmg}|g" -e "s|@DMG_SHA256@|${dmg_sha}|g" -e "s|@WARD_SHA256@|${ward_sha}|g" \
    "$1" >"$2"
  if grep -q '@[A-Z_0-9]*@' "$2"; then echo "unrendered placeholder in $2" >&2; exit 1; fi
}
render "$here/wardmast.rb.tmpl" "$out/wardmast.rb"
render "$here/ward.rb.tmpl" "$out/ward.rb"
echo "rendered $out/wardmast.rb and $out/ward.rb for $tag"
