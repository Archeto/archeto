#!/usr/bin/env bash
#
# Render the Homebrew cask (desktop .dmg) and formula (`archeto` CLI) from the
# templates in packaging/homebrew/ using a release's real version and digests
# (bd-dvonlz, PKG 30). Called by release.yml; also usable by hand.
#
#   scripts/render-homebrew.sh <tag> <arm-dmg> <arm-sha256> <intel-dmg> <intel-sha256> <archeto-sha256> <out-dir> [owner/repo]
#
# Writes <out-dir>/archeto-desktop.rb (cask) and <out-dir>/archeto.rb (formula). Refuses
# a malformed tag or digest, and fails if any @PLACEHOLDER@ is left over.
set -euo pipefail

[ $# -ge 7 ] || { echo "usage: $0 <tag> <arm-dmg> <arm-sha256> <intel-dmg> <intel-sha256> <archeto-sha256> <out-dir> [owner/repo]" >&2; exit 2; }
tag="$1"; dmg="$2"; dmg_sha="$3"; idmg="$4"; idmg_sha="$5"; cli_sha="$6"; out="$7"; repo="${8:-Archeto/archeto}"
here="$(cd "$(dirname "$0")/.." && pwd)/packaging/homebrew"

[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([-.+][0-9A-Za-z.-]+)?$ ]] || { echo "bad tag: $tag" >&2; exit 1; }
[[ "$dmg" =~ ^Wardmast-[0-9A-Za-z.+-]+-macos-arm64[A-Za-z-]*\.dmg$ ]] || { echo "bad dmg name: $dmg" >&2; exit 1; }
[[ "$dmg_sha" =~ ^[0-9a-f]{64}$ ]] || { echo "bad dmg sha256" >&2; exit 1; }
[[ "$idmg" =~ ^Wardmast-[0-9A-Za-z.+-]+-macos-x86_64[A-Za-z-]*\.dmg$ ]] || { echo "bad intel dmg name: $idmg" >&2; exit 1; }
[[ "$idmg_sha" =~ ^[0-9a-f]{64}$ ]] || { echo "bad intel dmg sha256" >&2; exit 1; }
[[ "$cli_sha" =~ ^[0-9a-f]{64}$ ]] || { echo "bad archeto sha256" >&2; exit 1; }
[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || { echo "bad repo: $repo" >&2; exit 1; }

mkdir -p "$out"
render() {
  sed -e "s|@VERSION@|${tag#v}|g" -e "s|@TAG@|${tag}|g" -e "s|@REPO@|${repo}|g" \
    -e "s|@DMG_NAME@|${dmg}|g" -e "s|@DMG_SHA256@|${dmg_sha}|g" \
    -e "s|@INTEL_DMG_NAME@|${idmg}|g" -e "s|@INTEL_DMG_SHA256@|${idmg_sha}|g" -e "s|@CLI_SHA256@|${cli_sha}|g" \
    "$1" >"$2"
  if grep -q '@[A-Z_0-9]*@' "$2"; then echo "unrendered placeholder in $2" >&2; exit 1; fi
}
render "$here/archeto-desktop.rb.tmpl" "$out/archeto-desktop.rb"
render "$here/archeto.rb.tmpl" "$out/archeto.rb"
echo "rendered $out/archeto-desktop.rb and $out/archeto.rb for $tag"
