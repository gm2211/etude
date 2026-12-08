#!/bin/bash
# Builds Stockfish 18 as an in-process static library for iOS (device arm64, simulator arm64) and macOS arm64
# (for `swift test`), packaged as ios/vendor/Stockfish.xcframework (module CStockfish), and puts the two NNUE
# nets plus Copying.txt in ios/vendor/nets/. The nets are not embedded: the app loads them with
# `setoption name EvalFile` / `EvalFileSmall`.
#
#   ios/scripts/build-stockfish-ios.sh
#
# Env:
#   SF_DEVICE_DOTPROD=1  build the device slice WITH (default: without) the ARMv8.2 dot-product instructions. They are missing
#                        on A12 (iPhone XS/XR), which iOS 17 and 18 still support; with them that chip crashes
#                        on the first evaluation. Default 0, so the device build runs on every chip iOS 17 supports.
#   SAFE_RUN=<path>      sandbox wrapper (default ~/.claude/bin/safe-run.sh); compiles run inside it when present.
#
# The source is the official sf_18 tag plus ios/Stockfish/sf18-inprocess.patch (applied once; re-running is safe).
set -euo pipefail
IOS="$(cd "$(dirname "$0")/.." && pwd -P)"
SRC="$IOS/vendor/Stockfish"
PATCH="$IOS/Stockfish/sf18-inprocess.patch"
BRIDGE="$IOS/Stockfish/bridge"
OUT="$IOS/vendor"
BUILD="$IOS/build/stockfish"
NETS="$OUT/nets"
SAFE_RUN="${SAFE_RUN:-$HOME/.claude/bin/safe-run.sh}"
DOTPROD_DEVICE="${SF_DEVICE_DOTPROD:-0}"

SOURCES=(benchmark.cpp bitboard.cpp evaluate.cpp misc.cpp movegen.cpp movepick.cpp position.cpp search.cpp
  thread.cpp timeman.cpp tt.cpp uci.cpp ucioption.cpp tune.cpp syzygy/tbprobe.cpp nnue/nnue_accumulator.cpp
  nnue/nnue_misc.cpp nnue/network.cpp nnue/features/half_ka_v2_hm.cpp nnue/features/full_threats.cpp
  engine.cpp score.cpp memory.cpp)

compile_slice() {   # compile_slice <slice> <target triple> <sdk> <dotprod 0|1>
  local slice=$1 target=$2 sdk=$3 dotprod=$4 objdir="$BUILD/$1/obj"
  local flags=(-target "$target" -isysroot "$(xcrun --sdk "$sdk" --show-sdk-path)" -std=c++17 -stdlib=libc++
    -O3 -funroll-loops -DNDEBUG -DIS_64BIT -DUSE_POPCNT -DUSE_NEON=8 -DNNUE_EMBEDDING_OFF -Wall -Wcast-qual
    -I "$SRC/src" -I "$BRIDGE")
  # Same defines as `make ARCH=apple-silicon`, minus -fno-exceptions (fatal errors are thrown to the bridge).
  [ "$dotprod" = 1 ] && flags+=(-DUSE_NEON_DOTPROD -march=armv8.2-a+dotprod)
  mkdir -p "$objdir"
  local pids=() f o
  for f in "${SOURCES[@]/#/$SRC/src/}" "$BRIDGE/stockfish_bridge.cpp"; do
    o="$objdir/$(basename "$(dirname "$f")")_$(basename "$f" .cpp).o"
    xcrun clang++ "${flags[@]}" -c "$f" -o "$o" &
    pids+=($!)
  done
  for p in "${pids[@]}"; do wait "$p"; done
  xcrun libtool -static -no_warning_for_no_symbols -o "$BUILD/$slice/libstockfish.a" "$objdir"/*.o
}

if [ "${1:-}" = "--compile" ]; then
  compile_slice ios-arm64 arm64-apple-ios17.0 iphoneos "${2:-1}"
  compile_slice ios-arm64-simulator arm64-apple-ios17.0-simulator iphonesimulator 1
  compile_slice macos-arm64 arm64-apple-macos14.0 macosx 1
  exit 0
fi

if [ ! -d "$SRC/.git" ]; then
  mkdir -p "$OUT"
  git clone --depth 1 --branch sf_18 https://github.com/official-stockfish/Stockfish "$SRC"
fi

if git -C "$SRC" apply --reverse --check "$PATCH" 2>/dev/null; then
  echo "In-process patch already applied"
else
  git -C "$SRC" apply "$PATCH"
  echo "Applied $(basename "$PATCH")"
fi

run_sandboxed() {   # run_sandboxed [--net] -- cmd...
  local net=()
  if [ "${1:-}" = "--net" ]; then net=(--net); shift; fi
  [ "${1:-}" = "--" ] && shift
  if [ -x "$SAFE_RUN" ]; then
    "$SAFE_RUN" -C "$IOS" "${net[@]+"${net[@]}"}" --xcode -- "$@"
  else
    "$@"
  fi
}

# --- Nets -----------------------------------------------------------------------------------------------------
mkdir -p "$NETS"
BIG=$(sed -n 's/^#define EvalFileDefaultNameBig "\(.*\)"/\1/p' "$SRC/src/evaluate.h")
SMALL=$(sed -n 's/^#define EvalFileDefaultNameSmall "\(.*\)"/\1/p' "$SRC/src/evaluate.h")
net_ok() {   # the file name carries the first 12 hex digits of its SHA-256
  local f="$1" want
  want="$(basename "$f" .nnue)"; want="${want#nn-}"
  [ -f "$f" ] && [ "$(shasum -a 256 "$f" | cut -c1-12)" = "$want" ]
}
for net in "$BIG" "$SMALL"; do
  net_ok "$NETS/$net" && continue
  # Reuse a copy the Mac build already has (this checkout or the main one) before downloading.
  MAIN="$(git -C "$IOS" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)/.."
  for cand in "$IOS/../mac/vendor/bin/$net" "$MAIN/mac/vendor/bin/$net" "$SRC/src/$net"; do
    if net_ok "$cand"; then cp -f "$cand" "$NETS/$net"; break; fi
  done
  if ! net_ok "$NETS/$net"; then
    run_sandboxed --net -- sh -c "cd '$SRC/src' && make net"
    cp -f "$SRC/src/$net" "$NETS/$net"
  fi
  net_ok "$NETS/$net" || { echo "Network $net failed its checksum" >&2; exit 1; }
done
cp -f "$SRC/Copying.txt" "$NETS/Copying.txt"

# --- Static libraries -----------------------------------------------------------------------------------------
rm -rf "$BUILD"; mkdir -p "$BUILD"
# The compile stage runs this script again inside the sandbox.
run_sandboxed -- bash "$IOS/scripts/build-stockfish-ios.sh" --compile "$DOTPROD_DEVICE"

# --- XCFramework ----------------------------------------------------------------------------------------------
HEADERS="$BUILD/Headers"
mkdir -p "$HEADERS"
cp -f "$BRIDGE/stockfish_bridge.h" "$HEADERS/"
cat > "$HEADERS/module.modulemap" <<'EOF'
module CStockfish {
    header "stockfish_bridge.h"
    link "c++"
    export *
}
EOF
rm -rf "$OUT/Stockfish.xcframework"
# The absolute path skips the sandbox's xcodebuild shim, whose build-only flags -create-xcframework rejects.
run_sandboxed -- /usr/bin/xcodebuild -create-xcframework \
  -library "$BUILD/ios-arm64/libstockfish.a" -headers "$HEADERS" \
  -library "$BUILD/ios-arm64-simulator/libstockfish.a" -headers "$HEADERS" \
  -library "$BUILD/macos-arm64/libstockfish.a" -headers "$HEADERS" \
  -output "$OUT/Stockfish.xcframework"

for s in ios-arm64 ios-arm64-simulator macos-arm64; do
  printf '%-22s %s\n' "$s" "$(du -h "$BUILD/$s/libstockfish.a" | cut -f1)"
done
echo "Built $OUT/Stockfish.xcframework and $NETS"
