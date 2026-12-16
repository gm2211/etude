#!/bin/bash
# Archive Étude for iOS and upload it to TestFlight.
#
#   ASC_KEY_ID=<id> ASC_ISSUER_ID=<uuid> ASC_KEY_PATH=<AuthKey_<id>.p8> ios/scripts/upload-testflight.sh [build-number]
#
# Needs, once, in the developer account (an API key cannot create them):
#   - the App Group group.app.chesslens.Etude, assigned to app.chesslens.Etude and app.chesslens.Etude.Share;
#   - the App Store Connect app record for app.chesslens.Etude.
# Needs ios/scripts/build-stockfish-ios.sh to have run (device slice without dot-product, so A12 runs it).
#
# The archive is built unsigned (inside ~/.claude/bin/safe-run.sh when it exists); the app and the extension are then
# signed ad hoc with their entitlements, so the export step, which re-signs with Xcode-managed distribution
# profiles, keeps the App Group. EXPORT_ONLY=1 stops after writing the .ipa to ios/build/export.
#
# If the asset compiler fails under the checkout's path ("failed to read asset tags"), run from a copy elsewhere.
set -euo pipefail
: "${ASC_KEY_ID:?}" "${ASC_ISSUER_ID:?}" "${ASC_KEY_PATH:?}"
here=$(cd "$(dirname "$0")/.." && pwd -P)
team=${DEVELOPMENT_TEAM:-6KQV68SJ5P}
build=${1:-}
cd "$here"
[ -f vendor/Stockfish.xcframework/ios-arm64/libstockfish.a ] || { echo "Run ios/scripts/build-stockfish-ios.sh first" >&2; exit 1; }
xcodegen generate -q
mkdir -p build
rm -rf build/Etude.xcarchive build/export

cmd=(xcodebuild -project Etude.xcodeproj -scheme Etude -configuration Release -destination 'generic/platform=iOS'
     -derivedDataPath build/dd-release -archivePath build/Etude.xcarchive archive CODE_SIGNING_ALLOWED=NO
     DEVELOPMENT_TEAM="$team")
[ -n "$build" ] && cmd+=(CURRENT_PROJECT_VERSION="$build")
if [[ -x "$HOME/.claude/bin/safe-run.sh" ]]; then
    "$HOME/.claude/bin/safe-run.sh" -C "$here" --allow-read "$here/../mac" --allow-write "$here/build" -- "${cmd[@]}" -quiet
else
    "${cmd[@]}" -quiet
fi

app=build/Etude.xcarchive/Products/Applications/Etude.app
codesign -f -s - --entitlements EtudeShare/EtudeShare.entitlements "$app/PlugIns/EtudeShare.appex"
codesign -f -s - --entitlements Etude/Etude.entitlements "$app"

opts=$(mktemp -t etude-export).plist
trap 'rm -f "$opts"' EXIT
cat > "$opts" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>export</string>
  <key>teamID</key><string>$team</string>
  <key>signingStyle</key><string>automatic</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
  <key>uploadSymbols</key><true/>
</dict></plist>
PLIST
auth=(-authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID")
xcodebuild -exportArchive -archivePath build/Etude.xcarchive -exportOptionsPlist "$opts" -exportPath build/export \
    -allowProvisioningUpdates "${auth[@]}"

ipa=$(ls build/export/*.ipa | head -1)
# The App Group must have survived the re-signing, in the app and in the extension.
tmp=$(mktemp -d); unzip -q "$ipa" -d "$tmp"
for b in "$tmp"/Payload/*.app "$tmp"/Payload/*.app/PlugIns/*.appex; do
    codesign -d --entitlements - "$b" 2>/dev/null | grep -q "group.app.chesslens.Etude" \
        || { echo "error: $(basename "$b") lost the App Group entitlement" >&2; rm -rf "$tmp"; exit 1; }
done
rm -rf "$tmp"
echo "exported $ipa"
[ -n "${EXPORT_ONLY:-}" ] && exit 0

key=(--api-key "$ASC_KEY_ID" --api-issuer "$ASC_ISSUER_ID" --p8-file-path "$ASC_KEY_PATH")
xcrun altool --validate-app -f "$ipa" -t ios "${key[@]}"
xcrun altool --upload-app -f "$ipa" -t ios "${key[@]}"
