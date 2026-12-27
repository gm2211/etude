# app-shell Specification

## Purpose

The macOS app shell: launch, saved state, sandbox and build.

## Requirements

### Requirement: The last game restores on launch

The app SHALL restore the last game, the selected line and which moves were explored on launch, SHALL decode saves written by older versions, and SHALL run inside the App Sandbox with read-only access to files the user picks.

- Implementation: mac/ChessLens/Model/AppModel.swift
- Implementation: mac/ChessLens/ChessLensApp.swift
- Implementation: mac/ChessLens/Views/ContentView.swift
- Implementation: mac/ChessLens/Views/Theme.swift
- Implementation: mac/ChessLens/Info.plist
- Implementation: mac/ChessLens/ChessLens.entitlements
- Implementation: mac/ChessLens/Snapshots/SnapshotMode.swift
- Implementation: mac/ChessLens/Snapshots/SimulationMode.swift
- Implementation: mac/scripts/build-app.sh
- Implementation: mac/scripts/render-snapshots.sh
- Implementation: mac/scripts/shots.sh
- Implementation: mac/scripts/gen-appicon.sh
- Formal: none (persistence round-trips covered by unit tests on the saved PGN and explored signature)
- Verify: test testExploredSignatureSurvivesPGNRoundTrip
- Verify: test testOldSaveWithoutExploredDecodesWithDefault
- Verify: test testImportedNodesAreNotExplored
- Verify: test testRoundTrip

#### Scenario: A save from an older version

- **WHEN** the saved game has no explored signature
- **THEN** it loads with nothing marked explored
