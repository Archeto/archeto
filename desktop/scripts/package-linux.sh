#!/usr/bin/env bash
# Collect and checksum the Linux desktop bundles (.deb, .rpm and .AppImage) produced
# by `cargo tauri build`.
#
#   desktop/scripts/package-linux.sh <bundle-dir> <out-dir> <version> [arch]
#
# Expects <bundle-dir>/deb/*.deb, <bundle-dir>/rpm/*.rpm and <bundle-dir>/appimage/*.AppImage and emits
# in <out-dir>:
#   Wardmast-<version>-linux-<arch>.deb
#   Wardmast-<version>-linux-<arch>.deb.sha256
#   Wardmast-<version>-linux-<arch>.rpm
#   Wardmast-<version>-linux-<arch>.rpm.sha256
#   Wardmast-<version>-linux-<arch>.AppImage
#   Wardmast-<version>-linux-<arch>.AppImage.sha256
#
# Offline-testable: desktop/scripts/test-package-linux.sh.
set -euo pipefail

bundle="${1:?usage: package-linux.sh <bundle-dir> <out-dir> <version> [arch]}"
out="${2:?usage: package-linux.sh <bundle-dir> <out-dir> <version> [arch]}"
version="${3:?usage: package-linux.sh <bundle-dir> <out-dir> <version> [arch]}"
arch="${4:-x86_64}"

die() { echo "package-linux: $*" >&2; exit 1; }
[ -d "$bundle" ] || die "$bundle is not a directory"

pick_one() {
  local kind="$1" pattern="$2"
  local matches=()
  shopt -s nullglob
  # shellcheck disable=SC2206
  matches=($pattern)
  shopt -u nullglob
  [ "${#matches[@]}" -eq 1 ] || die "expected 1 $kind matching $pattern, found ${#matches[@]}"
  printf '%s' "${matches[0]}"
}

deb_src="$(pick_one ".deb" "$bundle/deb/*.deb")"
rpm_src="$(pick_one ".rpm" "$bundle/rpm/*.rpm")"
appimage_src="$(pick_one ".AppImage" "$bundle/appimage/*.AppImage")"

mkdir -p "$out"
out="$(cd "$out" && pwd)"

deb_name="Wardmast-${version}-linux-${arch}.deb"
rpm_name="Wardmast-${version}-linux-${arch}.rpm"
appimage_name="Wardmast-${version}-linux-${arch}.AppImage"

cp "$deb_src" "$out/$deb_name"
cp "$rpm_src" "$out/$rpm_name"
cp "$appimage_src" "$out/$appimage_name"
chmod +x "$out/$appimage_name"

(
  cd "$out"
  sha256sum "$deb_name" >"${deb_name}.sha256"
  sha256sum "$rpm_name" >"${rpm_name}.sha256"
  sha256sum "$appimage_name" >"${appimage_name}.sha256"
  sha256sum -c "${deb_name}.sha256"
  sha256sum -c "${rpm_name}.sha256"
  sha256sum -c "${appimage_name}.sha256"
)

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### Linux desktop (${arch})"
    echo "- .deb: \`${deb_name}\`"
    echo "- .rpm: \`${rpm_name}\`"
    echo "- AppImage: \`${appimage_name}\`"
  } >>"$GITHUB_STEP_SUMMARY"
fi

echo "packaged Linux desktop artifacts in $out:"
ls -lh "$out/$deb_name" "$out/$rpm_name" "$out/$appimage_name"
