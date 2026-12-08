#!/bin/bash
# Deterministic screenshots of the iOS app on simulators.
#
#   ios/scripts/shots.sh <out-dir> [iphone-udid] [ipad-udid]
#
# Builds Etude for the simulator (through ~/.claude/bin/safe-run.sh when it exists), installs it on each booted
# device given, launches every snapshot (`-snapshot <name>`) in light and dark, waits for the screen to settle and
# saves <out-dir>/<device>-<name>-<scheme>.png. Snapshot mode reads and writes no saved game and prompts for nothing.
#
# Orientation: the iPhone is turned by the app itself (`-snapshotOrientation`); PHONE_LANDSCAPE=1 adds an
# "iphone-landscape" pass. iPadOS ignores an app's rotation request (multitasking apps follow the device) and simctl
# cannot rotate, so the iPad is shot as the simulator stands and named "ipad" or "ipad-landscape" from the image's
# shape: rotate it in Simulator (Device > Rotate Left) and run again with only the iPad UDID for the other one.
#
# Env: SCHEMES="light dark" NAMES="empty game ..." SETTLE=4 (seconds) SKIP_BUILD=1 PHONE_LANDSCAPE=1
set -euo pipefail

out=${1:?usage: shots.sh <out-dir> [iphone-udid] [ipad-udid]}
iphone=${2:-}
ipad=${3:-}
here=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$out"
out=$(cd "$out" && pwd)

bundle=app.chesslens.Etude
schemes=${SCHEMES:-light dark}
settle=${SETTLE:-4}
common="empty game review moment ask lesson play play-setup import import-confirm settings-engine settings-ai settings-voice"
phone_only="tab-engine tab-ask"

if [[ -z "${SKIP_BUILD:-}" ]]; then
    (cd "$here" && xcodegen generate -q)
    cmd=(xcodebuild -project Etude.xcodeproj -scheme Etude -sdk iphonesimulator
         -destination 'generic/platform=iOS Simulator' -derivedDataPath build/dd build)
    if [[ -x "$HOME/.claude/bin/safe-run.sh" ]]; then
        "$HOME/.claude/bin/safe-run.sh" -C "$here" --allow-read "$here/../mac" --allow-write "$here/build" -- "${cmd[@]}" -quiet
    else
        (cd "$here" && "${cmd[@]}" -quiet)
    fi
fi
app="$here/build/dd/Build/Products/Debug-iphonesimulator/Etude.app"
[[ -d "$app" ]] || { echo "shots: $app is missing; build first" >&2; exit 1; }

shoot() {  # udid device-label orientation names...
    local udid=$1 label=$2 orient=$3; shift 3
    local name scheme wait
    for name in "$@"; do
        for scheme in $schemes; do
            xcrun simctl terminate "$udid" "$bundle" >/dev/null 2>&1 || true
            xcrun simctl ui "$udid" appearance "$scheme" >/dev/null 2>&1 || true
            xcrun simctl launch "$udid" "$bundle" -snapshot "$name" -snapshotScheme "$scheme" \
                -snapshotOrientation "$orient" >/dev/null
            wait=$settle
            case $name in
                import-confirm) wait=$((settle + 16)) ;;     # the board recognizer is slow on a simulator
                empty|game|tab-engine|play) wait=$((settle + 3)) ;;
            esac
            sleep "$wait"
            local file="$out/$label-$name-$scheme.png"
            xcrun simctl io "$udid" screenshot --type=png "$file" >/dev/null 2>&1
            if [[ $label == ipad ]] && is_landscape "$file"; then
                mv -f "$file" "$out/ipad-landscape-$name-$scheme.png"
                file="$out/ipad-landscape-$name-$scheme.png"
            fi
            echo "$(basename "$file")"
        done
    done
    xcrun simctl terminate "$udid" "$bundle" >/dev/null 2>&1 || true
    if [[ $orient == landscape ]]; then     # hand the device back upright
        xcrun simctl launch "$udid" "$bundle" -snapshotOrientation portrait -snapshot empty >/dev/null 2>&1 || true
        sleep 2
        xcrun simctl terminate "$udid" "$bundle" >/dev/null 2>&1 || true
    fi
}

names_or() { echo "${NAMES:-$1}"; }

is_landscape() {
    local w h
    w=$(sips -g pixelWidth "$1" 2>/dev/null | awk '/pixelWidth/ {print $2}')
    h=$(sips -g pixelHeight "$1" 2>/dev/null | awk '/pixelHeight/ {print $2}')
    [[ -n $w && -n $h && $w -gt $h ]]
}

if [[ -n "$iphone" ]]; then
    xcrun simctl install "$iphone" "$app"
    # shellcheck disable=SC2046
    shoot "$iphone" iphone portrait $(names_or "$common $phone_only")
    if [[ -n "${PHONE_LANDSCAPE:-}" ]]; then
        # shellcheck disable=SC2046
        shoot "$iphone" iphone-landscape landscape $(names_or "$common $phone_only")
    fi
fi
if [[ -n "$ipad" ]]; then
    xcrun simctl install "$ipad" "$app"
    # shellcheck disable=SC2046
    shoot "$ipad" ipad any $(names_or "$common")
fi
echo "shots: wrote $out"
