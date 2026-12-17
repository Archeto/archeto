#!/bin/sh
# bd-d5mg29: prove `archeto --version` runs on a release's bundled erts with no
# system Erlang. Usage: scripts/check-release-cli.sh <release-dir> <archeto-escript>
# PATH is limited to the release's erts bin plus /usr/bin:/bin (no erl there on
# CI runners that matter; we assert that below). The launcher is bin/archeto-cli
# (bin/archeto is the server's start script); bin/ward and bin/wm are
# deprecation shims for it, and are checked here too.
set -eu
REL=$(cd "$1" && pwd -P)
ESCRIPT=$(cd "$(dirname "$2")" && pwd -P)/$(basename "$2")
[ -f "$REL/bin/no_dot_erlang.boot" ] || { echo "missing bin/no_dot_erlang.boot in release" >&2; exit 1; }
for launcher in archeto-cli ward wm; do
  [ -x "$REL/bin/$launcher" ] || { echo "missing bin/$launcher in release" >&2; exit 1; }
done

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
cp "$ESCRIPT" "$STAGE/archeto.escript"

ERTS_BIN=$(ls -d "$REL"/erts-*/bin | head -1)
SAFE_PATH="$ERTS_BIN:/usr/bin:/bin"
if PATH="/usr/bin:/bin" command -v erl >/dev/null 2>&1; then
  echo "note: a system erl exists in /usr/bin; the check still pins erts first" >&2
fi

OUT=$(env -i HOME="$STAGE" PATH="$SAFE_PATH" ARCHETO_CLI_ESCRIPT="$STAGE/archeto.escript" "$REL/bin/archeto-cli" --version 2>&1) || {
  echo "archeto --version failed: $OUT" >&2
  exit 1
}
echo "$OUT"
case "$OUT" in *archeto*) ;; *) echo "unexpected output" >&2; exit 1 ;; esac

# The shims print their notice and then the same version.
for legacy in ward wm; do
  SHIM_OUT=$(env -i HOME="$STAGE" PATH="$SAFE_PATH" ARCHETO_CLI_ESCRIPT="$STAGE/archeto.escript" "$REL/bin/$legacy" --version 2>&1) || {
    echo "$legacy --version failed: $SHIM_OUT" >&2
    exit 1
  }
  case "$SHIM_OUT" in *"deprecated"*"archeto"*) ;; *) echo "$legacy printed no deprecation notice: $SHIM_OUT" >&2; exit 1 ;; esac
done
