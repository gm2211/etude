#!/bin/bash
# Build (Debug) and render whole-window Mac reference screenshots, one per iOS snapshot state, light and dark.
# Usage: window-shots.sh <out-dir>   (files: <out-dir>/mac-<state>-<light|dark>.png, 1160x780 pt at scale 2)
# The built app is App-Sandboxed, which cannot nest inside safe-run's sandbox, so a copy is re-signed ad hoc WITHOUT
# entitlements and run inside safe-run (the renderer reads and writes nothing of the user's).
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=${1:-build/window-shots}
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
xcodegen generate >/dev/null
~/.claude/bin/safe-run.sh -C "$PWD" --allow-read /Users/gmecocci/projects/etude/mac/vendor -- xcodebuild -scheme ChessLens -configuration Debug -derivedDataPath build/dd-winshots build CODE_SIGN_IDENTITY=- 2>&1 | grep -E "error:|BUILD (SUCCEEDED|FAILED)" | sort -u
SRC=build/dd-winshots/Build/Products/Debug/Etude.app
APP=build/snap-win/Etude.app
rm -rf build/snap-win && mkdir -p build/snap-win
cp -R "$SRC" "$APP"
codesign --force --deep --sign - "$APP" >/dev/null 2>&1
~/.claude/bin/safe-run.sh -C "$PWD" --allow-write "$OUT" -- "$APP/Contents/MacOS/Etude" --render-window-snapshots "$OUT"
rm -rf build/snap-win
