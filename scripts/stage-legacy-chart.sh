#!/usr/bin/env bash
#
# Stage the pre-rename flavour of the node chart (bd-6e5shj, ARC-R4):
#
#   scripts/stage-legacy-chart.sh <chart-dir> <out-dir> <legacy-owner>
#
# Copies charts/archeto-node to <out-dir> (which must not exist) and renames the
# chart to `wardmast-node` with its default controller image and `chartRef` under
# `ghcr.io/<legacy-owner>/wardmast-*`, so `helm package <out-dir>` yields the chart
# older primaries and runbooks still install, pulling the legacy-named controller
# image. Templates are untouched: Kubernetes object names stay the chart's (the
# cluster migration is R6, docs/rename/archeto.md). Retired with the shims (R8).
set -euo pipefail

[ $# -eq 3 ] || { echo "usage: $0 <chart-dir> <out-dir> <legacy-owner>" >&2; exit 2; }
src="$1"; out="$2"; owner="$3"
[[ "$owner" =~ ^[A-Za-z0-9_.-]+$ ]] || { echo "bad legacy owner '${owner}'" >&2; exit 2; }
[ -f "$src/Chart.yaml" ] || { echo "no Chart.yaml in ${src}" >&2; exit 1; }
[ ! -e "$out" ] || { echo "${out} already exists" >&2; exit 1; }

cp -R "$src" "$out"
sed -i.bak -e 's|^name: archeto-node$|name: wardmast-node|' "$out/Chart.yaml"
sed -i.bak \
  -e "s|^\\( *repository: \\)ghcr.io/[A-Za-z0-9_.-]*/archeto-controller\$|\\1ghcr.io/${owner}/wardmast-controller|" \
  -e "s|^chartRef: oci://ghcr.io/[A-Za-z0-9_.-]*/charts/archeto-node\$|chartRef: oci://ghcr.io/${owner}/charts/wardmast-node|" \
  "$out/values.yaml"
rm -f "$out/Chart.yaml.bak" "$out/values.yaml.bak"
grep -q '^name: wardmast-node$' "$out/Chart.yaml" || { echo "chart rename failed" >&2; exit 1; }
grep -q "ghcr.io/${owner}/wardmast-controller" "$out/values.yaml" || { echo "values rewrite failed" >&2; exit 1; }
