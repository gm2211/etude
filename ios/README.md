# Étude for iPhone and iPad

The iOS app (iOS 17+, universal) is the Mac app's own code: the `Etude` target compiles the sources in
`mac/ChessLens` (with `#if os(macOS)` where the platforms differ) plus the iOS-only files in `ios/Etude`. The model,
review, import, lesson and play code is shared; only the window chrome, the engine transport, the AI bridge and the
share extension are per platform.

| | Mac | iPhone / iPad |
|---|---|---|
| Engine | Stockfish 18 as a child process | Stockfish 18 in-process (`StockfishKit`, an xcframework built from the same sources with a small patch for per-instance input and output) |
| AI providers | BYOS Node sidecar | `BYOSKit`, a Swift port of the same providers and sign-in flows (`mac/Packages/BYOSKit`) |
| Sign-in page | default browser | Safari sheet inside the app |
| Secrets | Keychain, behind the sidecar | Keychain (`KeychainSecretStore`) |
| Screenshot import | paste, drop | Photos picker, paste, Files, share sheet |
| Voices | system voices, Kokoro (optional download) | system voices |

## Build

```sh
ios/scripts/build-stockfish-ios.sh     # Stockfish.xcframework + NNUE nets into ios/vendor (gitignored)
cd ios && xcodegen generate            # writes Etude.xcodeproj (gitignored) from project.yml
xcodebuild -project Etude.xcodeproj -scheme Etude -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath build/dd build
xcrun simctl install booted build/dd/Build/Products/Debug-iphonesimulator/Etude.app
```

The device slice is built without the ARM dot-product extension by default so it runs on every iOS 17 device
(A12 and later); set `SF_DEVICE_DOTPROD=1` for A13 and newer only.

To run on a device under another team, pass `DEVELOPMENT_TEAM=<id>` (the project carries the author's) and register the App Group
`group.app.chesslens.Etude` for both App IDs; the share extension hands items to the app through that group.

## TestFlight

```sh
ASC_KEY_ID=… ASC_ISSUER_ID=… ASC_KEY_PATH=…/AuthKey_….p8 ios/scripts/upload-testflight.sh [build-number]
```

Archives Release for devices, signs through Xcode-managed distribution profiles with an App Store Connect API key,
checks that the App Group entitlement survived, validates and uploads. An API key cannot create the App Group or the
app record; both are made once by hand (the script's header says where).

## Targets

- `Etude`: the app. Bundle id `app.chesslens.Etude`, opens `.pgn` files, handles `etude://import?id=…`.
- `EtudeShare`: share extension. Takes a PGN file, an image (a board screenshot), a link (lichess, chess.com,
  chessgames.com, any page serving PGN) or text (PGN or FEN), writes it to the App Group inbox and opens the app,
  which shows the same import confirmation card a paste does.
- `EtudeUITests`: moves by tap and by drag, swipe to step, long-press menus, Copy PGN.

## Layout

- iPhone portrait: board on top, then a panel with Moves / Review / Engine / Ask tabs.
- iPhone landscape and iPad: board on the left, the Mac's side column on the right.
- Settings, Import, Play setup and the lesson player are sheets.

## Tests and screenshots

```sh
(cd mac/Packages/ChessCore && swift test)      # also BoardVision, VoiceKit, BYOSKit
(cd ios/Packages/StockfishKit && swift test)   # the in-process engine, on the Mac slice
ios/scripts/sim-smoke.sh <udid>                # engine inside a simulator: search, nets, restart
ios/scripts/shots.sh <out-dir> <iphone-udid> [ipad-udid]
(cd ios && xcodebuild -project Etude.xcodeproj -scheme EtudeUITests \
  -destination 'platform=iOS Simulator,id=<udid>' -derivedDataPath build/dd test)
```

`shots.sh` launches the app once per screen with `-snapshot <name> -snapshotScheme light|dark`
(`-snapshotOrientation landscape` for the sideways pass): fixed game, fixed engine lines, no saved state, no prompts.
The Mac renders the same screens with `mac/scripts/window-shots.sh`. Both sets are in
[docs/ios-screenshots](../docs/ios-screenshots) (half resolution).

`mac/Packages/BYOSKit` also builds `byos-probe`, a command-line check of the provider list, key validation and the
sign-in address each provider would open.

## Known gaps

- Kokoro (the downloadable neural voice) is Mac only; iOS uses the system voices.
- Not yet run on a physical device, and no provider sign-in has been completed end to end on iOS (the sign-in pages
  and the loopback listener are verified; the token exchange needs a real account).
- The system Paste button cannot be driven by UI automation, so clipboard import is covered by unit tests and by
  hand only.
- iPad landscape is verified through the snapshot path, which draws the window sideways; real device rotation was
  not exercised.
- A revoked OpenRouter, Hugging Face or xAI key is not flagged as needing reconnection until a request fails.
