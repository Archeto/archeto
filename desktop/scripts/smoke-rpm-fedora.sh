#!/usr/bin/env bash
# Install the .rpm in a clean fedora:latest container and check it: metadata,
# `dnf install` (every Requires must resolve from Fedora's repos), the shell
# binary's shared-library linkage and the bundled release's `version`.
#
# This is the documented metadata/install fallback, not the full GUI smoke: a
# webview in a bare container has no GPU, session bus, /dev/fuse or sandbox and
# is not reliable there. The .deb and AppImage run start -> dashboard -> Quit
# on the runner (desktop/scripts/smoke.sh).
#
#   desktop/scripts/smoke-rpm-fedora.sh <path-to-.rpm>
#
# Needs docker on the host. The container-side half is `--inside`, run by this
# script itself; it is not meant to be called directly.
set -euo pipefail

if [ "${1:-}" = "--inside" ]; then
  rpm_file="${2:?rpm path}"
  echo "== rpm metadata =="
  rpm -qpi "$rpm_file"
  rpm -qpR "$rpm_file" | tee /tmp/requires.txt
  for dep in webkit2gtk4.1 gtk3 libayatana-appindicator-gtk3 libsecret; do
    grep -q "^${dep}" /tmp/requires.txt || { echo "MISSING Requires: ${dep}" >&2; exit 1; }
  done

  echo "== dnf install (dependency resolution) =="
  dnf install -y ./"$(basename "$rpm_file")" shadow-utils util-linux
  test -x /usr/bin/wardmast-desktop
  test -x /usr/lib/Wardmast/release/bin/wardmast
  command -v secret-tool # libsecret provides it; the app shells out to it

  echo "== linkage: every shared library of the shell resolves =="
  if ldd /usr/bin/wardmast-desktop | grep -i "not found"; then
    echo "MISSING shared libraries for wardmast-desktop" >&2
    exit 1
  fi

  echo "== bundled release runs =="
  useradd -m smoke
  runuser -u smoke -- env HOME=/home/smoke RELEASE_DISTRIBUTION=none \
    /usr/lib/Wardmast/release/bin/wardmast version
  echo "RPM SMOKE PASS (metadata + dnf install + linkage + release version)"
  exit 0
fi


rpm_file="${1:?usage: smoke-rpm-fedora.sh <path-to-.rpm>}"
[ -f "$rpm_file" ] || { echo "smoke-rpm-fedora: $rpm_file not found" >&2; exit 1; }
rpm_dir="$(cd "$(dirname "$rpm_file")" && pwd)"
here="$(cd "$(dirname "$0")" && pwd)"

exec docker run --rm \
  -v "$rpm_dir:/pkg:ro" -v "$here:/desktop/scripts:ro" -w /pkg \
  fedora:latest \
  bash /desktop/scripts/smoke-rpm-fedora.sh --inside "/pkg/$(basename "$rpm_file")"
