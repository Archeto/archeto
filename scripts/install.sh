#!/usr/bin/env bash
#
# Wardmast installer for Linux and macOS (bd-dvonlz, PKG 30).
#
#   curl -fsSLO https://github.com/wardmast/wardmast/releases/latest/download/install.sh
#   less install.sh && bash install.sh
#
# Detects OS and architecture, downloads the matching asset from a GitHub
# release, checks its .sha256 and refuses on a mismatch. It never pipes
# downloaded bytes into a shell and never runs sudo: for a .deb it prints the
# `sudo apt install` line and stops.
#
# Components (--component, default chosen per platform):
#   desktop  the desktop app: macOS arm64 .dmg; Linux x86_64 .deb (when dpkg
#            exists) or .AppImage
#   server   the self-contained server tarball (Linux x86_64, macOS arm64/x86_64)
#   cli      only the `ward` CLI escript (needs Erlang/OTP on PATH)
# Default: desktop on linux-x86_64 and macos-arm64, server on macos-x86_64
# (there is no Intel desktop build).
#
# Options:
#   --version TAG      release tag (default: the latest release)
#   --component NAME   desktop | server | cli
#   --dest DIR         where downloads / the server release / ward go
#   --print-asset      only print the selected asset names and exit
#   --dry-run          alias of --print-asset
#   -h, --help
#
# Environment: WARDMAST_REPO (owner/name, default wardmast/wardmast),
# WARDMAST_BASE_URL (release download base; tests use file://),
# WARDMAST_INSTALL_OS / WARDMAST_INSTALL_ARCH (override uname).
#
# Signatures: when `cosign` is on PATH and the release carries a
# <asset>.sigstore.json bundle, it is verified against the release workflow's
# identity. Otherwise the script says so and relies on the checksum alone.
set -euo pipefail

REPO="${WARDMAST_REPO:-wardmast/wardmast}"
BASE_URL="${WARDMAST_BASE_URL:-https://github.com/${REPO}/releases/download}"
TAG=""
COMPONENT=""
DEST=""
PRINT_ONLY=0

say() { printf '%s\n' "$*"; }
die() { printf 'install.sh: %s\n' "$*" >&2; exit 1; }

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
  case "$1" in
    --version) [ $# -ge 2 ] || die "--version needs a value"; TAG="$2"; shift 2 ;;
    --component) [ $# -ge 2 ] || die "--component needs a value"; COMPONENT="$2"; shift 2 ;;
    --dest) [ $# -ge 2 ] || die "--dest needs a value"; DEST="$2"; shift 2 ;;
    --print-asset | --dry-run) PRINT_ONLY=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

# ---- platform ---------------------------------------------------------------

os_raw="${WARDMAST_INSTALL_OS:-$(uname -s)}"
arch_raw="${WARDMAST_INSTALL_ARCH:-$(uname -m)}"

case "$os_raw" in
  Linux | linux) OS=linux ;;
  Darwin | darwin | macos) OS=macos ;;
  *) die "unsupported OS '$os_raw' (Linux and macOS only)" ;;
esac
case "$arch_raw" in
  x86_64 | amd64) ARCH=x86_64 ;;
  arm64 | aarch64) ARCH=arm64 ;;
  *) die "unsupported architecture '$arch_raw'" ;;
esac
PLATFORM="${OS}-${ARCH}"
case "$PLATFORM" in
  linux-x86_64 | macos-arm64 | macos-x86_64) ;;
  *) die "no Wardmast build for ${PLATFORM} (builds: linux-x86_64, macos-arm64, macos-x86_64)" ;;
esac

if [ -z "$COMPONENT" ]; then
  if [ "$PLATFORM" = "macos-x86_64" ]; then COMPONENT=server; else COMPONENT=desktop; fi
fi
case "$COMPONENT" in desktop | server | cli) ;; *) die "unknown component '$COMPONENT'" ;; esac
if [ "$COMPONENT" = desktop ] && [ "$PLATFORM" = "macos-x86_64" ]; then
  die "there is no Intel Mac desktop build; use --component server (or cli)"
fi

# ---- release tag ------------------------------------------------------------

if [ -z "$TAG" ]; then
  if [ -n "${WARDMAST_LATEST_TAG:-}" ]; then
    TAG="$WARDMAST_LATEST_TAG"
  else
    final="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/${REPO}/releases/latest")" \
      || die "could not look up the latest release; pass --version vX.Y.Z"
    TAG="${final##*/}"
  fi
fi
case "$TAG" in v[0-9]*) ;; *) die "release tag '$TAG' does not look like vX.Y.Z" ;; esac
VERSION="${TAG#v}"

# ---- asset selection --------------------------------------------------------
# CANDIDATES: asset names to try in order; the first whose .sha256 downloads wins.
# (The .dmg name carries -unsigned / -unnotarised until signing lands.)

use_deb=0
case "$COMPONENT" in
  desktop)
    if [ "$OS" = macos ]; then
      CANDIDATES="Wardmast-${VERSION}-macos-arm64.dmg Wardmast-${VERSION}-macos-arm64-unnotarised.dmg Wardmast-${VERSION}-macos-arm64-unsigned.dmg"
    elif command -v dpkg >/dev/null 2>&1 && [ "${WARDMAST_INSTALL_FORMAT:-}" != appimage ]; then
      use_deb=1
      CANDIDATES="Wardmast-${VERSION}-linux-x86_64.deb"
    else
      CANDIDATES="Wardmast-${VERSION}-linux-x86_64.AppImage"
    fi
    ;;
  server)
    if [ "$OS" = linux ]; then
      CANDIDATES="arbiter-${TAG}-linux.tar.gz"
    else
      CANDIDATES="arbiter-${TAG}-darwin-${ARCH}.tar.gz"
    fi
    ;;
  cli) CANDIDATES="ward" ;;
esac

if [ "$PRINT_ONLY" = 1 ]; then
  say "platform=${PLATFORM}"
  say "component=${COMPONENT}"
  say "tag=${TAG}"
  for c in $CANDIDATES; do say "asset=${c}"; done
  exit 0
fi

# ---- download + verify ------------------------------------------------------

[ -n "$DEST" ] || DEST="${WARDMAST_INSTALL_DEST:-$HOME/.wardmast}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/wardmast-install.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

fetch() { curl -fsSL --proto '=https,file' -o "$2" "${BASE_URL}/${TAG}/$1"; }

hash_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

ASSET=""
for c in $CANDIDATES; do
  if fetch "${c}.sha256" "${WORK}/${c}.sha256" 2>/dev/null; then ASSET="$c"; break; fi
done
[ -n "$ASSET" ] || die "no asset for ${PLATFORM}/${COMPONENT} found on release ${TAG} (tried: ${CANDIDATES})"

say "Downloading ${ASSET} (${TAG}, ${PLATFORM})"
fetch "$ASSET" "${WORK}/${ASSET}" || die "download of ${ASSET} failed"

# First field of the .sha256 line is the digest (the `ward` one names a build path).
expected="$(awk 'NR==1 {print $1}' "${WORK}/${ASSET}.sha256")"
actual="$(hash_of "${WORK}/${ASSET}")"
if [ -z "$expected" ] || [ "$expected" != "$actual" ]; then
  die "CHECKSUM MISMATCH for ${ASSET}: expected '${expected}', got '${actual}'. Nothing was installed."
fi
say "sha256 OK: ${actual}"

if command -v cosign >/dev/null 2>&1; then
  if fetch "${ASSET}.sigstore.json" "${WORK}/${ASSET}.sigstore.json" 2>/dev/null; then
    repo_re="$(printf '%s' "$REPO" | sed 's/[.[\*^$()+?{}|]/\\&/g')"
    cosign verify-blob \
      --bundle "${WORK}/${ASSET}.sigstore.json" \
      --certificate-oidc-issuer https://token.actions.githubusercontent.com \
      --certificate-identity-regexp "^https://github\\.com/(?i:${repo_re})/\\.github/workflows/release\\.yml@refs/(tags/v.+|heads/main)\$" \
      "${WORK}/${ASSET}" >/dev/null 2>&1 \
      || die "cosign signature verification FAILED for ${ASSET}. Nothing was installed."
    say "cosign signature OK"
  else
    say "NOTE: this release has no ${ASSET}.sigstore.json; signature check skipped (checksum only)."
  fi
else
  say "NOTE: cosign not found; signature check skipped (checksum only). Install cosign to verify sigstore bundles."
fi

# ---- install ----------------------------------------------------------------

mkdir -p "$DEST"
DEST="$(cd "$DEST" && pwd)"
case "$COMPONENT" in
  desktop)
    if [ "$use_deb" = 1 ]; then
      out="${DEST}/downloads"; mkdir -p "$out"; cp "${WORK}/${ASSET}" "${out}/${ASSET}"
      say "Verified. To install (needs sudo, so it is not run for you):"
      say "  sudo apt install ${out}/${ASSET}"
    elif [ "$OS" = macos ]; then
      out="${DEST}/downloads"; mkdir -p "$out"; cp "${WORK}/${ASSET}" "${out}/${ASSET}"
      say "Verified. Open ${out}/${ASSET} and drag Wardmast to Applications."
      case "$ASSET" in
        *-unsigned.dmg | *-unnotarised.dmg)
          say "This .dmg is not notarised: on first launch right-click the app and choose Open." ;;
      esac
    else
      mkdir -p "$HOME/.local/bin"
      cp "${WORK}/${ASSET}" "$HOME/.local/bin/Wardmast.AppImage"; chmod +x "$HOME/.local/bin/Wardmast.AppImage"
      say "Installed ~/.local/bin/Wardmast.AppImage (needs FUSE 2; see the install docs)."
    fi
    ;;
  server)
    rel="${DEST}/releases/${TAG}"
    mkdir -p "$rel"
    tar -xzf "${WORK}/${ASSET}" -C "$rel"
    ln -sfn "releases/${TAG}" "${DEST}/current"
    mkdir -p "$HOME/.local/bin"
    ln -sf "${DEST}/current/bin/ward" "$HOME/.local/bin/ward"
    say "Installed ${TAG} in ${rel}; ward linked in ~/.local/bin (make sure it is on PATH)."
    say "Next: set WARDMAST_CLOAK_KEY in ${DEST}/wardmast.env, then run: ward install service"
    ;;
  cli)
    mkdir -p "$HOME/.local/bin"
    cp "${WORK}/${ASSET}" "$HOME/.local/bin/ward"; chmod +x "$HOME/.local/bin/ward"
    say "Installed ~/.local/bin/ward (an escript: needs Erlang/OTP on PATH)."
    ;;
esac
