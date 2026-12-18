#!/usr/bin/env bash
# Install the .rpm in a clean fedora:latest container and smoke it, the way the
# .deb is smoked on the runner: metadata, `dnf install` (every Requires must
# resolve from Fedora's repos), then start -> dashboard -> Quit -> release stops
# (desktop/scripts/smoke.sh under xvfb, as an unprivileged user).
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
  dnf install -y ./"$(basename "$rpm_file")" \
    xorg-x11-server-Xvfb xauth python3 curl procps-ng shadow-utils util-linux \
    mesa-dri-drivers dbus-daemon
  test -x /usr/bin/wardmast-desktop
  test -x /usr/lib/Wardmast/release/bin/wardmast
  command -v secret-tool # libsecret provides it; the app shells out to it

  echo "== smoke: start, dashboard, Quit stops the release =="
  useradd -m smoke
  repo="$(cd "$(dirname "$0")/.." && pwd)"
  exec runuser -u smoke -- env \
    HOME=/home/smoke \
    DATABASE_PATH=/home/smoke/arbiter.sqlite3 \
    RELEASE_DISTRIBUTION=none RELEASE_NODE=desktop_smoke_rpm PHX_SERVER=true \
    WEBKIT_DISABLE_COMPOSITING_MODE=1 WEBKIT_DISABLE_DMABUF_RENDERER=1 \
    LIBGL_ALWAYS_SOFTWARE=1 GDK_BACKEND=x11 \
    WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS=1 \
    SMOKE_EXPECT_DATA_HOME=/home/smoke/.wardmast \
    dbus-run-session -- "$repo/scripts/smoke.sh" /usr/bin/wardmast-desktop
fi

rpm_file="${1:?usage: smoke-rpm-fedora.sh <path-to-.rpm>}"
[ -f "$rpm_file" ] || { echo "smoke-rpm-fedora: $rpm_file not found" >&2; exit 1; }
rpm_dir="$(cd "$(dirname "$rpm_file")" && pwd)"
here="$(cd "$(dirname "$0")" && pwd)"

exec docker run --rm \
  -v "$rpm_dir:/pkg:ro" -v "$here:/desktop/scripts:ro" -w /pkg \
  fedora:latest \
  bash /desktop/scripts/smoke-rpm-fedora.sh --inside "/pkg/$(basename "$rpm_file")"
