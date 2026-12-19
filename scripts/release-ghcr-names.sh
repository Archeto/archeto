#!/usr/bin/env bash
#
# GHCR names for a release (bd-6e5shj, ARC-R4). One place for what release.yml's
# publish jobs, the chart defaults and the docs all quote:
#
#   scripts/release-ghcr-names.sh <owner>      # prints KEY=VALUE lines
#
# New names live under the repo owner and say `archeto`. The LEGACY_* names are
# the pre-rename ones (`wardmast-controller`, `wardmast-worker-base`, chart
# `wardmast-node`) under the old owner (LEGACY_GHCR_OWNER, default `wardmast`):
# the owner older charts, servers (`ClusterInstall`) and runbooks pull from. They
# are published for the shim window only (docs/rename/archeto.md, R8 retires them).
set -euo pipefail

owner="${1:-}"
[[ "$owner" =~ ^[A-Za-z0-9_.-]+$ ]] || { echo "usage: $0 <owner> (got '${owner}')" >&2; exit 2; }
owner="$(printf '%s' "$owner" | tr '[:upper:]' '[:lower:]')"
legacy="${LEGACY_GHCR_OWNER:-wardmast}"
[[ "$legacy" =~ ^[A-Za-z0-9_.-]+$ ]] || { echo "bad LEGACY_GHCR_OWNER '${legacy}'" >&2; exit 2; }
legacy="$(printf '%s' "$legacy" | tr '[:upper:]' '[:lower:]')"

cat <<OUT
CONTROLLER=ghcr.io/${owner}/archeto-controller
WORKER_BASE=ghcr.io/${owner}/archeto-worker-base
CHARTS=oci://ghcr.io/${owner}/charts
CHART_REPO=ghcr.io/${owner}/charts/archeto-node
SERVER_CHART_REPO=ghcr.io/${owner}/charts/archeto
LEGACY_OWNER=${legacy}
LEGACY_CONTROLLER=ghcr.io/${legacy}/wardmast-controller
LEGACY_WORKER_BASE=ghcr.io/${legacy}/wardmast-worker-base
LEGACY_CHARTS=oci://ghcr.io/${legacy}/charts
LEGACY_CHART_REPO=ghcr.io/${legacy}/charts/wardmast-node
OUT
