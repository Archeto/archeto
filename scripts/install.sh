#!/usr/bin/env bash
#
# Archeto installer for Linux and macOS (bd-dvonlz, PKG 30).
#
#   curl -fsSLO https://github.com/Archeto/archeto/releases/latest/download/install.sh
#   less install.sh && bash install.sh
#
# Detects OS and architecture, downloads the matching asset from a GitHub
# release, checks its .sha256 and refuses on a mismatch. It never pipes
# downloaded bytes into a shell and never runs sudo: for a .deb it prints the
# `sudo apt install` line and stops.
#
# Components (--component, default chosen per platform):
#   desktop  the desktop app: macOS arm64/x86_64 .dmg; Linux x86_64 .deb (when dpkg
#            exists), .rpm (when only rpm exists) or .AppImage
#   server   the self-contained server tarball (Linux x86_64, macOS arm64/x86_64)
#   cli      only the `archeto` CLI escript (needs Erlang/OTP on PATH)
# Default: desktop on every supported platform.
#
# Options:
#   --version TAG      release tag (default: the latest release)
#   --component NAME   desktop | server | cli
#   --dest DIR         where downloads / the server release go
#   --print-asset      only print the selected asset names and exit
#   --dry-run          alias of --print-asset
#   -h, --help
#
# Environment: ARCHETO_REPO (owner/name, default Archeto/archeto),
# ARCHETO_BASE_URL (release download base; tests use file://),
# ARCHETO_INSTALL_OS / ARCHETO_INSTALL_ARCH (override uname), ARCHETO_INSTALL_DEST,
# ARCHETO_INSTALL_FORMAT, ARCHETO_LATEST_TAG. The pre-rename WARDMAST_* spellings are
# still read when the ARCHETO_* one is unset (shim window, docs/rename/archeto.md).
#
# Destination: without --dest or ARCHETO_INSTALL_DEST, the data home Archeto.Env
# resolves: ~/.archeto, or an existing ~/.wardmast on a host
# scripts/migrate-to-archeto.sh has not moved.
#
# Release assets: archeto-<tag>-* first; releases also carry the pre-rename arbiter-<tag>-*
# twins (and a pre-rename release only those), which are tried next.
#
# Signatures: when `cosign` is on PATH and the release carries a
# <asset>.sigstore.json bundle, it is verified against the release workflow's
# identity. Otherwise the script says so and relies on the checksum alone.
set -euo pipefail

REPO="${ARCHETO_REPO:-${WARDMAST_REPO:-Archeto/archeto}}"
BASE_URL="${ARCHETO_BASE_URL:-${WARDMAST_BASE_URL:-https://github.com/${REPO}/releases/download}}"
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

os_raw="${ARCHETO_INSTALL_OS:-${WARDMAST_INSTALL_OS:-$(uname -s)}}"
arch_raw="${ARCHETO_INSTALL_ARCH:-${WARDMAST_INSTALL_ARCH:-$(uname -m)}}"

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
  *) die "no Archeto build for ${PLATFORM} (builds: linux-x86_64, macos-arm64, macos-x86_64)" ;;
esac

if [ -z "$COMPONENT" ]; then COMPONENT=desktop; fi
case "$COMPONENT" in desktop | server | cli) ;; *) die "unknown component '$COMPONENT'" ;; esac

# ---- release tag ------------------------------------------------------------

if [ -z "$TAG" ]; then
  if [ -n "${ARCHETO_LATEST_TAG:-${WARDMAST_LATEST_TAG:-}}" ]; then
    TAG="${ARCHETO_LATEST_TAG:-$WARDMAST_LATEST_TAG}"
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
use_rpm=0
case "$COMPONENT" in
  desktop)
    if [ "$OS" = macos ]; then
      CANDIDATES="Archeto-${VERSION}-macos-${ARCH}.dmg Archeto-${VERSION}-macos-${ARCH}-unnotarised.dmg Archeto-${VERSION}-macos-${ARCH}-unsigned.dmg Wardmast-${VERSION}-macos-${ARCH}.dmg Wardmast-${VERSION}-macos-${ARCH}-unnotarised.dmg Wardmast-${VERSION}-macos-${ARCH}-unsigned.dmg"
    elif command -v dpkg >/dev/null 2>&1 && [ "${ARCHETO_INSTALL_FORMAT:-${WARDMAST_INSTALL_FORMAT:-}}" != appimage ]; then
      use_deb=1
      CANDIDATES="Archeto-${VERSION}-linux-x86_64.deb Wardmast-${VERSION}-linux-x86_64.deb"
    elif command -v rpm >/dev/null 2>&1 && [ "${ARCHETO_INSTALL_FORMAT:-${WARDMAST_INSTALL_FORMAT:-}}" != appimage ]; then
      use_rpm=1
      CANDIDATES="Archeto-${VERSION}-linux-x86_64.rpm Wardmast-${VERSION}-linux-x86_64.rpm"
    else
      CANDIDATES="Archeto-${VERSION}-linux-x86_64.AppImage Wardmast-${VERSION}-linux-x86_64.AppImage"
    fi
    ;;
  server)
    if [ "$OS" = linux ]; then
      CANDIDATES="archeto-${TAG}-linux.tar.gz arbiter-${TAG}-linux.tar.gz wardmast-${TAG}-linux.tar.gz"
    else
      CANDIDATES="archeto-${TAG}-darwin-${ARCH}.tar.gz arbiter-${TAG}-darwin-${ARCH}.tar.gz wardmast-${TAG}-darwin-${ARCH}.tar.gz"
    fi
    ;;
  # `archeto` since the rename; `ward` is what an older release publishes.
  cli) CANDIDATES="archeto ward" ;;
esac

if [ "$PRINT_ONLY" = 1 ]; then
  say "platform=${PLATFORM}"
  say "component=${COMPONENT}"
  say "tag=${TAG}"
  for c in $CANDIDATES; do say "asset=${c}"; done
  exit 0
fi

# ---- download + verify ------------------------------------------------------

[ -n "$DEST" ] || DEST="${ARCHETO_INSTALL_DEST:-${WARDMAST_INSTALL_DEST:-}}"
if [ -z "$DEST" ]; then
  DEST="$HOME/.archeto"
  if [ ! -d "$DEST" ] && [ -d "$HOME/.wardmast" ]; then DEST="$HOME/.wardmast"; fi
fi
WORK="$(mktemp -d "${TMPDIR:-/tmp}/archeto-install.XXXXXX")"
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

# First field of the .sha256 line is the digest (the CLI one names a build path).
expected="$(awk 'NR==1 {print $1}' "${WORK}/${ASSET}.sha256")"
actual="$(hash_of "${WORK}/${ASSET}")"
if [ -z "$expected" ] || [ "$expected" != "$actual" ]; then
  die "CHECKSUM MISMATCH for ${ASSET}: expected '${expected}', got '${actual}'. Nothing was installed."
fi
say "sha256 OK: ${actual}"

if command -v cosign >/dev/null 2>&1; then
  if fetch "${ASSET}.sigstore.json" "${WORK}/${ASSET}.sigstore.json" 2>/dev/null; then
    repo_re="$(printf '%s' "$REPO" | sed 's/[.[\*^$()+?{}|]/\\&/g')"
    # Releases cut before the repo moved to Archeto/archeto were signed by the workflow of
    # Wardmast/wardmast (the identity is baked into the signature), so accept it for the
    # project's own repo. A fork's slug never inherits it.
    case "$(printf '%s' "$REPO" | tr '[:upper:]' '[:lower:]')" in
      archeto/archeto) repo_re="${repo_re}|wardmast/wardmast" ;;
    esac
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
    if [ "$use_rpm" = 1 ]; then
      out="${DEST}/downloads"; mkdir -p "$out"; cp "${WORK}/${ASSET}" "${out}/${ASSET}"
      say "Verified. To install (needs sudo, so it is not run for you):"
      say "  sudo dnf install ${out}/${ASSET}"
    elif [ "$use_deb" = 1 ]; then
      out="${DEST}/downloads"; mkdir -p "$out"; cp "${WORK}/${ASSET}" "${out}/${ASSET}"
      say "Verified. To install (needs sudo, so it is not run for you):"
      say "  sudo apt install ${out}/${ASSET}"
    elif [ "$OS" = macos ]; then
      out="${DEST}/downloads"; mkdir -p "$out"; cp "${WORK}/${ASSET}" "${out}/${ASSET}"
      say "Verified. Open ${out}/${ASSET} and drag Archeto to Applications."
      if [ -d /Applications/Wardmast.app ]; then
        say "Upgrading? Remove /Applications/Wardmast.app, then open Archeto once: until you do, the"
        say "login item still points at the old app, and it takes over the login item on that first start."
      fi
      case "$ASSET" in
        *-unsigned.dmg | *-unnotarised.dmg)
          say "This .dmg is not notarised: on first launch right-click the app and choose Open." ;;
      esac
    else
      mkdir -p "$HOME/.local/bin"
      cp "${WORK}/${ASSET}" "$HOME/.local/bin/Archeto.AppImage"; chmod +x "$HOME/.local/bin/Archeto.AppImage"
      say "Installed ~/.local/bin/Archeto.AppImage (needs FUSE 2; see the install docs)."
      # An install from before the rename left Wardmast.AppImage here (this script put
      # it there), and a "Start at login" autostart entry may name that path. The app
      # only re-points that entry when it is launched, so keep the old path alive as a
      # link to the new build: the next login still starts the app, and that first
      # start rewrites the entry to Archeto.AppImage.
      if [ -e "$HOME/.local/bin/Wardmast.AppImage" ] || [ -L "$HOME/.local/bin/Wardmast.AppImage" ]; then
        ln -sf Archeto.AppImage "$HOME/.local/bin/Wardmast.AppImage"
        say "Linked the earlier ~/.local/bin/Wardmast.AppImage to Archeto.AppImage (old login items keep working)."
      fi
    fi
    ;;
  server)
    rel="${DEST}/releases/${TAG}"
    mkdir -p "$rel"
    tar -xzf "${WORK}/${ASSET}" -C "$rel"
    ln -sfn "releases/${TAG}" "${DEST}/current"
    mkdir -p "$HOME/.local/bin"
    # `archeto` and its short alias `ato` run the release's bundled CLI launcher
    # (bin/archeto-cli; a release from before the rename has it as bin/ward).
    # `ward` and `wm` stay as links to the deprecation shims for old scripts.
    cli_launcher="archeto-cli"
    [ -e "${DEST}/current/bin/archeto-cli" ] || cli_launcher="ward"
    ln -sf "${DEST}/current/bin/${cli_launcher}" "$HOME/.local/bin/archeto"
    ln -sf "${DEST}/current/bin/${cli_launcher}" "$HOME/.local/bin/ato"
    for legacy in ward wm; do
      if [ -e "${DEST}/current/bin/${legacy}" ]; then
        ln -sf "${DEST}/current/bin/${legacy}" "$HOME/.local/bin/${legacy}"
      fi
    done
    say "Installed ${TAG} in ${rel}; archeto (short alias: ato) linked in ~/.local/bin (make sure it is on PATH)."
    # The env file of the install's generation (Archeto.Footprint.env_file/1).
    env_file="${DEST}/archeto.env"
    if [ ! -e "$env_file" ] && [ -e "${DEST}/wardmast.env" ]; then env_file="${DEST}/wardmast.env"; fi
    say "Next: set WARDMAST_CLOAK_KEY in ${env_file}, then run: archeto install service"
    ;;
  cli)
    mkdir -p "$HOME/.local/bin"
    cp "${WORK}/${ASSET}" "$HOME/.local/bin/archeto"; chmod +x "$HOME/.local/bin/archeto"
    ln -sf archeto "$HOME/.local/bin/ato"
    # `ward` and `wm` become deprecation shims: a notice, then the same CLI.
    for legacy in ward wm; do
      shim="$HOME/.local/bin/${legacy}.new"
      {
        printf '#!/bin/sh\n'
        printf "echo '%s: note: \`%s\` is deprecated; use \`archeto\` (or \`ato\`) instead.' >&2\n" "$legacy" "$legacy"
        printf 'dir=$(CDPATH= cd -- "$(dirname -- "$0")" 2>/dev/null && pwd)\n'
        printf 'exec "$dir/archeto" "$@"\n'
      } >"$shim"
      chmod +x "$shim"
      mv -f "$shim" "$HOME/.local/bin/${legacy}"
    done
    say "Installed ~/.local/bin/archeto, with ato as its short alias (an escript: needs Erlang/OTP on PATH)."
    ;;
esac
