#!/usr/bin/env bash
# Offline test for package-linux.sh: verifies artifact naming, +x on AppImage,
# sha256 generation/verification, and failure when either bundle is missing.
#
#   desktop/scripts/test-package-linux.sh
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$here/package-linux.sh"
root="$(mktemp -d "${TMPDIR:-/tmp}/pkglinux.XXXXXX")"
trap 'rm -rf "$root"' EXIT
failures=0

fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }
ok() { echo "ok: $*"; }

make_bundle() {
  local dir="$1"
  mkdir -p "$dir/deb" "$dir/appimage" "$dir/rpm"
  printf 'fake-rpm' >"$dir/rpm/Archeto-1.2.3-1.x86_64.rpm"
  printf 'fake-deb' >"$dir/deb/Archeto_1.2.3_amd64.deb"
  printf 'fake-appimage' >"$dir/appimage/Archeto_1.2.3_amd64.AppImage"
  chmod 0644 "$dir/appimage/Archeto_1.2.3_amd64.AppImage"
}

# --- 1. both .deb and .AppImage are packaged and checksummed ------------------
d="$root/ok"
make_bundle "$d/bundle"
"$script" "$d/bundle" "$d/out" "1.2.3" "x86_64" >"$d/stdout" 2>"$d/stderr"

[ -f "$d/out/Archeto-1.2.3-linux-x86_64.deb" ] \
  && ok "deb named Archeto-<version>-linux-x86_64.deb" || fail "missing deb"
[ -f "$d/out/Archeto-1.2.3-linux-x86_64.AppImage" ] \
  && ok "AppImage named Archeto-<version>-linux-x86_64.AppImage" || fail "missing AppImage"
[ -x "$d/out/Archeto-1.2.3-linux-x86_64.AppImage" ] \
  && ok "AppImage is executable" || fail "AppImage not executable"
(cd "$d/out" && sha256sum -c "Archeto-1.2.3-linux-x86_64.deb.sha256" && sha256sum -c "Archeto-1.2.3-linux-x86_64.AppImage.sha256") >/dev/null \
  && ok "sha256 files verify with relative paths" || fail "sha256 verification failed"

[ -f "$d/out/Archeto-1.2.3-linux-x86_64.rpm" ] \
  && ok "rpm named Archeto-<version>-linux-x86_64.rpm" || fail "missing rpm"
(cd "$d/out" && sha256sum -c "Archeto-1.2.3-linux-x86_64.rpm.sha256") >/dev/null \
  && ok "rpm sha256 verifies" || fail "rpm sha256 verification failed"

# --- 2. missing AppImage fails loudly -----------------------------------------
d2="$root/no-appimage"
make_bundle "$d2/bundle"
rm -f "$d2/bundle/appimage/"*
set +e
"$script" "$d2/bundle" "$d2/out" "1.2.3" "x86_64" >"$d2/stdout" 2>"$d2/stderr"
code=$?
set -e
[ "$code" -ne 0 ] && grep -q "AppImage" "$d2/stderr" \
  && ok "missing AppImage fails loudly" || fail "missing AppImage did not fail ($code)"

# --- 3. missing .deb fails loudly ---------------------------------------------
d3="$root/no-deb"
make_bundle "$d3/bundle"
rm -f "$d3/bundle/deb/"*
set +e
"$script" "$d3/bundle" "$d3/out" "1.2.3" "x86_64" >"$d3/stdout" 2>"$d3/stderr"
code=$?
set -e
[ "$code" -ne 0 ] && grep -q "\.deb" "$d3/stderr" \
  && ok "missing .deb fails loudly" || fail "missing .deb did not fail ($code)"

# --- 4. missing .rpm fails loudly ---------------------------------------------
d4="$root/no-rpm"
make_bundle "$d4/bundle"
rm -f "$d4/bundle/rpm/"*
set +e
"$script" "$d4/bundle" "$d4/out" "1.2.3" "x86_64" >"$d4/stdout" 2>"$d4/stderr"
code=$?
set -e
[ "$code" -ne 0 ] && grep -q "\.rpm" "$d4/stderr" \
  && ok "missing .rpm fails loudly" || fail "missing .rpm did not fail ($code)"

# --- 5. rpm smoke: strict boot supplies runtime.exs' required env --------------
rpm_smoke="$here/smoke-rpm-fedora.sh"
wf="$here/../../.github/workflows/desktop.yml"
sed -n '/run_release() {/,/^  }/p' "$rpm_smoke" | grep -q 'SECRET_KEY_BASE=' \
  && ok "rpm smoke run_release sets SECRET_KEY_BASE" || fail "run_release lacks SECRET_KEY_BASE (eval fails strict)"
grep -q 'SMOKE_STRICT:-}" = 1' "$rpm_smoke" \
  && ok "rpm smoke honors SMOKE_STRICT=1" || fail "no SMOKE_STRICT override"
grep -q 'SMOKE_STRICT: "1"' "$wf" \
  && ok "desktop.yml runs the rpm smoke strict" || fail "desktop.yml does not set SMOKE_STRICT"

if [ "$failures" -ne 0 ]; then
  echo "$failures failure(s)" >&2
  exit 1
fi
echo "ALL PASS"
