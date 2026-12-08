#!/bin/bash
# Runs in-process Stockfish inside a booted iOS Simulator: one engine at depth 14, three raw engines at once, and
# three of the app's UCIEngine actors at once (analysis, play, AI tool) plus a restart.
#   ios/scripts/sim-smoke.sh [simulator-udid]     (default: the first booted simulator)
# Needs ios/scripts/build-stockfish-ios.sh first. Compiles inside safe-run; only `simctl spawn` runs outside.
set -euo pipefail
IOS="$(cd "$(dirname "$0")/.." && pwd -P)"
MAC="$IOS/../mac"; MAC="$(cd "$MAC" && pwd -P)"
UDID="${1:-$(xcrun simctl list devices booted | sed -n 's/.*(\([0-9A-F-]\{36\}\)) (Booted).*/\1/p' | head -1)}"
[ -n "$UDID" ] || { echo "No booted simulator" >&2; exit 1; }
SLICE="$IOS/vendor/Stockfish.xcframework/ios-arm64-simulator"
[ -f "$SLICE/libstockfish.a" ] || { echo "Run ios/scripts/build-stockfish-ios.sh first" >&2; exit 1; }
WORK="$IOS/build/sim-smoke"
rm -rf "$WORK"; mkdir -p "$WORK/Networks"
# Hard links, not symlinks: UCIEngine picks the bigger file as EvalFile by its size, and a symlink's own size is not
# the net's.
for f in "$IOS"/vendor/nets/nn-*.nnue; do ln -f "$f" "$WORK/Networks/" 2>/dev/null || cp -f "$f" "$WORK/Networks/"; done

cat > "$WORK/build.sh" <<SH
set -euo pipefail
cd "$WORK"
SDK=\$(xcrun --sdk iphonesimulator --show-sdk-path)
T=arm64-apple-ios17.0-simulator
xcrun swiftc -target \$T -sdk "\$SDK" -O -swift-version 6 -parse-as-library -emit-library -static -emit-module \
  -module-name ChessCore -o libChessCore.a "$MAC"/Packages/ChessCore/Sources/ChessCore/*.swift
xcrun swiftc -target \$T -sdk "\$SDK" -O -swift-version 6 -parse-as-library -emit-library -static -emit-module \
  -module-name StockfishKit -I "$SLICE/Headers" -o libStockfishKit.a \
  "$IOS"/Packages/StockfishKit/Sources/StockfishKit/*.swift
xcrun swiftc -target \$T -sdk "\$SDK" -O -swift-version 6 -I . -I "$SLICE/Headers" -L . -lChessCore -lStockfishKit \
  "$SLICE/libstockfish.a" -lc++ -o sim-smoke "$IOS/Tools/SimSmoke/main.swift" "$MAC/ChessLens/Engine/UCIEngine.swift"
SH
~/.claude/bin/safe-run.sh -C "$IOS" --xcode --allow-read "$MAC/Packages/ChessCore" --allow-read "$MAC/ChessLens/Engine" \
  -- bash "$WORK/build.sh"
xcrun simctl spawn "$UDID" "$WORK/sim-smoke"
