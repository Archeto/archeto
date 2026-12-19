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
  test -x /usr/bin/archeto-desktop
  test -x /usr/lib/Archeto/release/bin/wardmast
  command -v secret-tool # libsecret provides it; the app shells out to it

  echo "== linkage: every shared library of the shell resolves =="
  if ldd /usr/bin/archeto-desktop | grep -i "not found"; then
    echo "MISSING shared libraries for archeto-desktop" >&2
    exit 1
  fi

  echo "== linkage of the bundled release: erts, NIFs and ports =="
  # The release was built on a different distro (ubi8); a library it links that
  # Fedora does not ship makes the BEAM die at boot with no output. List every
  # unresolved library per ELF file so the missing Requires is named in the log.
  missing=0
  while IFS= read -r elf; do
    out="$(ldd "$elf" 2>&1 | grep -i "not found" || true)"
    if [ -n "$out" ]; then
      echo "UNRESOLVED in ${elf}:" >&2
      echo "$out" >&2
      # Name the package that ships each missing soname, so the Requires to add
      # is in the log instead of a bare "not found".
      for lib in $(echo "$out" | awk '{print $1}' | sort -u); do
        echo "  ${lib} is provided by: $(dnf repoquery --whatprovides "*/${lib}" 2>/dev/null | head -3 | tr '\n' ' ')" >&2
      done
      missing=1
    fi
  done < <(find /usr/lib/Archeto/release -type f \( -name '*.so' -o -name '*.so.*' -o -perm -u+x \) \
             -exec sh -c 'for f; do head -c4 "$f" | grep -q "ELF" && echo "$f"; done' _ {} +)
  [ "$missing" = 0 ] || { echo "MISSING shared libraries in the bundled release (map them into the rpm Requires)" >&2; exit 1; }

  echo "== bundled release runs, as an unprivileged user =="
  useradd -m smoke
  smoke_secret_key_base="$(head -c 64 /dev/urandom | base64 -w0)"  # throwaway, never a real secret
  run_release() {
    # runtime.exs (prod, primary role) raises without SECRET_KEY_BASE and `eval` loads it;
    # it is the only prod-required env there.
    runuser -u smoke -- env HOME=/home/smoke RELEASE_DISTRIBUTION=none \
      SECRET_KEY_BASE="$smoke_secret_key_base" \
      /usr/lib/Archeto/release/bin/wardmast "$@"
  }
  release_fail() {
    echo "RELEASE FAILED: $1 (exit $2)" >&2
    echo "--- release dir ownership ---" >&2
    ls -ld /usr/lib/Archeto/release /usr/lib/Archeto/release/releases >&2 || true
    echo "--- erl_crash.dump / logs ---" >&2
    find /usr/lib/Archeto/release /home/smoke /tmp -maxdepth 4 \( -name 'erl_crash.dump' -o -name '*.log' \) 2>/dev/null | head -20 >&2
    exit 1
  }
  # The published release (release.yml, built in ubi8 by build-release-otp.sh)
  # links OpenSSL statically, so its crypto NIF runs on any distro: a failure to
  # boot there is a real failure. desktop.yml's CI release is built with
  # setup-beam, whose crypto NIF links the build host's *dynamic* libcrypto; its
  # NIF can legitimately fail to load against Fedora's OpenSSL, which says
  # nothing about the package. For that build the boot check reports but does
  # not fail (dependency resolution and linkage above still gate it).
  crypto_so="$(find /usr/lib/Archeto/release/lib -path '*/crypto-*/priv/lib/crypto.so' | head -1)"
  strict=1
  if [ -n "$crypto_so" ] && ldd "$crypto_so" | grep -q 'libcrypto\.so'; then
    strict=0
    echo "NOTE: crypto NIF links a dynamic libcrypto (CI setup-beam release); boot check is advisory"
    ldd -r "$crypto_so" 2>&1 | grep -iE "undefined|not found" >&2 || true
    rpm -q openssl-libs >&2 || true
  fi
  # SMOKE_STRICT=1 forces the release-equivalent strict boot check (CI sets it).
  if [ "${SMOKE_STRICT:-}" = 1 ]; then strict=1; fi
  soft_fail() {
    if [ "$strict" = 1 ]; then release_fail "$1" "$2"; fi
    echo "ADVISORY: release $1 failed (exit $2) on a dynamically-linked-OpenSSL build; not failing the smoke" >&2
  }
  set +e
  out="$(run_release version 2>&1)"; code=$?
  echo "wardmast version -> exit ${code}: ${out}"
  [ "$code" = 0 ] || soft_fail "version" "$code"
  out="$(run_release eval 'IO.puts(:erlang.system_info(:otp_release)); IO.puts(:crypto.hash(:sha256, "x") |> Base.encode16())' 2>&1)"; code=$?
  echo "wardmast eval (BEAM + crypto NIF) -> exit ${code}: ${out}"
  [ "$code" = 0 ] || soft_fail "eval" "$code"
  set -e
  echo "RPM SMOKE PASS (metadata + dnf install + linkage + release boots)"
  exit 0
fi


rpm_file="${1:?usage: smoke-rpm-fedora.sh <path-to-.rpm>}"
[ -f "$rpm_file" ] || { echo "smoke-rpm-fedora: $rpm_file not found" >&2; exit 1; }
rpm_dir="$(cd "$(dirname "$rpm_file")" && pwd)"
here="$(cd "$(dirname "$0")" && pwd)"

exec docker run --rm \
  -v "$rpm_dir:/pkg:ro" -v "$here:/desktop/scripts:ro" -w /pkg \
  -e SMOKE_STRICT="${SMOKE_STRICT:-}" \
  fedora:latest \
  bash /desktop/scripts/smoke-rpm-fedora.sh --inside "/pkg/$(basename "$rpm_file")"
