#!/bin/bash
# Builds the hidpify CLI/daemon binary and installs it to ~/.local/bin
# (override with PREFIX=/some/dir), RE-SIGNING after the copy.
#
# Why the re-sign matters: SPM emits a "linker-signed" ad-hoc signature that is
# valid in place but gets invalidated by copying. `codesign --verify` still
# passes, yet launchd/taskgated rejects the moved binary at spawn time with
# "Invalid Signature" and SIGKILLs it — so the LaunchAgent (KeepAlive) restarts
# it in a tight crash loop (the daemon "turns on and off"). A fresh ad-hoc
# `codesign --force -s -` after the copy produces a self-contained signature
# that survives, so the daemon launches cleanly. Always install via this script
# (or otherwise re-sign after copying) rather than a bare `cp`.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

echo "==> swift build -c release"
swift build -c release

PREFIX="${PREFIX:-$HOME/.local/bin}"
DEST="$PREFIX/hidpify"

mkdir -p "$PREFIX"
rm -f "$DEST"
cp .build/release/hidpify "$DEST"
codesign --force -s - "$DEST"

echo "==> installed $DEST (re-signed ad-hoc)"
codesign -dv "$DEST" 2>&1 | grep -i "signature\|flags" | head -1 || true
# Another `hidpify` (e.g. Homebrew's /opt/homebrew/bin/hidpify) can shadow this
# one or be shadowed by it, so `hidpify --version` silently reports a different
# install than the one just built. Point out every other copy on PATH.
OTHERS="$(which -a hidpify 2>/dev/null | grep -vx "$DEST" | sort -u || true)"
if [ -n "$OTHERS" ]; then
    printf '    warning: other hidpify binaries are on your PATH:\n'
    printf '      %s\n' $OTHERS
    printf '    `hidpify` runs %s. Keep one install and remove the others.\n' "$(command -v hidpify)"
fi

echo "==> if the daemon is running, reload it:  launchctl kickstart -k gui/\$(id -u)/dev.irae.hidpify"
