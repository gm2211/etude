#!/usr/bin/env bash
# Runs every native test suite and writes the JUnit reports that formal/specify.json lists under testReports.
# Locally, run it inside the sandbox: ~/.claude/bin/safe-run.sh -C . -- scripts/test.sh
# Needs `npm ci --ignore-scripts` at the root and in mac/Sidecar, and the sherpa-onnx static libraries for
# KokoroTTS (mac/scripts/fetch-kokoro.sh, or KOKORO_LIB pointing at a lib/ directory).
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
reports="$root/reports"
mkdir -p "$reports"
kokoro_lib="${KOKORO_LIB:-$root/mac/vendor/kokoro/lib}"
status=0
run() { echo "==> $*"; "$@" || status=1; }

# XCTest writes JUnit only with --parallel; swift-testing writes <name>-swift-testing.xml beside it.
# One worker: AITimeoutTests use short real-time windows that contend with parallel workers on CI.
run swift test --parallel --num-workers 1 --package-path mac/Packages/ChessCore --xunit-output "$reports/chesscore.xml"
# Release, as the app ships, and one worker: recognition timing is only meaningful in an optimised build
# that is not sharing the CPU with the real-board test.
# testRecognitionTiming checks the 5 s budget on a real Mac (about 0.35 s there); GitHub's virtualised macOS runners
# take 5-6 s for Vision alone, so CI leaves that one performance check to local runs.
vision_skip=()
if [ -n "${CI:-}" ]; then vision_skip=(--skip testRecognitionTiming); fi
run swift test --parallel --num-workers 1 -c release --package-path mac/Packages/BoardVision ${vision_skip[@]+"${vision_skip[@]}"} --xunit-output "$reports/boardvision.xml"
run swift test --parallel --package-path mac/Packages/VoiceKit --xunit-output "$reports/voicekit.xml"
run swift test --parallel --package-path mac/Packages/KokoroTTS -Xlinker -L"$kokoro_lib" --xunit-output "$reports/kokorotts.xml"
run swift test --parallel --package-path mac/Sidecar/byos/byos-core/swift --xunit-output "$reports/byoscore.xml"
run sh -c 'cd mac/Sidecar && node --test --test-reporter=spec --test-reporter-destination=stdout --test-reporter=junit --test-reporter-destination="$1" test/*.test.mjs' sh "$reports/sidecar.xml"
run node --test --test-reporter=spec --test-reporter-destination=stdout --test-reporter=junit --test-reporter-destination="$reports/repo.xml" "tests/repo/*.test.mjs"
exit "$status"
