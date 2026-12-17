#!/bin/sh
# Fetch one pinned `claude` CLI from the npm registry, verified, into DEST.
# Usage: fetch-claude.sh <version> <dest-dir> [platform]
#
# Mirrors Archeto.Worker.CliFetcher's "claude" recipe (the ELF lives in the
# platform package `@anthropic-ai/claude-code-linux-<arch>`, never the main
# package) and its integrity rule: the registry's `dist.integrity` (SRI sha512)
# must match the downloaded tarball, and the tarball URL must stay on the
# registry host. A mismatch, a missing integrity value or a foreign host fails
# the build; nothing is installed on failure.
set -eu

version="${1:?usage: fetch-claude.sh <version> <dest-dir> [linux-x64|linux-arm64]}"
dest="${2:?usage: fetch-claude.sh <version> <dest-dir> [linux-x64|linux-arm64]}"
registry="${NPM_REGISTRY:-https://registry.npmjs.org}"

case "$version" in
  [0-9]*.[0-9]*.[0-9]*) ;;
  *) echo "fetch-claude: not a plain x.y.z version: $version" >&2; exit 2 ;;
esac
case "$version" in
  *[!0-9.]*) echo "fetch-claude: not a plain x.y.z version: $version" >&2; exit 2 ;;
esac

platform="${3:-}"
if [ -z "$platform" ]; then
  case "$(uname -m)" in
    x86_64 | amd64) platform=linux-x64 ;;
    aarch64 | arm64) platform=linux-arm64 ;;
    *) echo "fetch-claude: unsupported architecture $(uname -m)" >&2; exit 2 ;;
  esac
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

pkg="@anthropic-ai/claude-code-${platform}"
curl -fsSL --retry 3 "${registry}/${pkg}/${version}" -o "$work/meta.json"

# The registry answers minified JSON; `tarball` and `integrity` are plain
# strings with no quotes or escapes in them, so grep -o is enough (the slim
# image has no jq).
field() { grep -o "\"$1\":\"[^\"]*\"" "$work/meta.json" | head -n1 | cut -d'"' -f4; }
tarball="$(field tarball)"
integrity="$(field integrity)"

case "$tarball" in
  "${registry}/"*) ;;
  *) echo "fetch-claude: tarball URL is not on ${registry}: $tarball" >&2; exit 1 ;;
esac
case "$integrity" in
  sha512-*) ;;
  *) echo "fetch-claude: registry gave no sha512 integrity for ${pkg}@${version}" >&2; exit 1 ;;
esac

curl -fsSL --retry 3 "$tarball" -o "$work/claude.tgz"
actual="sha512-$(openssl dgst -sha512 -binary "$work/claude.tgz" | openssl base64 -A)"
if [ "$actual" != "$integrity" ]; then
  echo "fetch-claude: integrity mismatch for ${pkg}@${version}" >&2
  echo "  registry: $integrity" >&2
  echo "  download: $actual" >&2
  exit 1
fi

tar -xzf "$work/claude.tgz" -C "$work" package/claude
mkdir -p "$dest"
install -m 0755 "$work/package/claude" "$dest/claude"
echo "fetch-claude: ${pkg}@${version} -> ${dest}/claude"
