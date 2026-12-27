# engine-analysis Specification

## Purpose

Live Stockfish analysis: how engine output becomes the lines the user sees and how long it may run.

## Requirements

### Requirement: Snapshots never mix search depths

Live analysis SHALL publish engine lines only as complete snapshots: every expected MultiPV line, all from the same search depth, with each published depth deeper than the last. A late secondary line from another depth SHALL be ignored.

- Implementation: mac/Packages/ChessCore/Sources/ChessCore/SnapshotAccumulator.swift
- Implementation: mac/Packages/ChessCore/Sources/ChessCore/UCI.swift
- Formal: quint formal/models/SnapshotAccumulator.qnt snapshotInvariant main=Accumulator
- Formal: quint formal/models/SnapshotAccumulator.qnt snapshotInvariant main=AccumulatorBefore expect=fails
- Verify: test testEmitsOncePerDepthWithAllPVs
- Verify: test testForwardJumpStartsNewDepthAndRepeatsAreIgnored
- Verify: test testLearnsWhenEngineSendsFewerThanExpected
- Verify: test testIgnoresPrimaryBoundLines
- Verify: test testReplaysQuintTracesThroughSnapshotAccumulator
- Verify: test testParseInfoMateAndBounds
- Caller: mac/ChessLens/Engine/EngineController.swift
- Test-source: mac/Packages/ChessCore/Tests/ChessCoreTests/SnapshotAccumulatorTests.swift

#### Scenario: A late line from the previous depth

- **WHEN** depth 3 line 1 has arrived and line 2 of depth 2 arrives late
- **THEN** no snapshot is published until line 2 of depth 3 arrives

### Requirement: Revisiting a position resumes its time budget

Time spent analysing a position SHALL count across revisits, so going back and forth never restarts a spent budget; only Keep thinking (one more budget period from that moment, or no limit when the budget is Unlimited) or a reset SHALL grant more time, and analysis SHALL not run past the granted time.

- Implementation: mac/Packages/ChessCore/Sources/ChessCore/EngineBudget.swift
- Implementation: mac/ChessLens/Engine/EngineController.swift
- Implementation: mac/ChessLens/Views/EngineStrip.swift
- Formal: quint formal/models/EngineBudget.qnt budgetSticky main=Ledger
- Formal: quint formal/models/EngineBudget.qnt budgetSticky main=LedgerBefore expect=fails
- Formal: quint formal/models/EngineBudget.qnt boundedSpend main=Ledger
- Formal: quint formal/models/EngineBudget.qnt boundedSpend main=LedgerUnguarded expect=fails
- Verify: test testTimeCountsAcrossRevisits
- Verify: test testKeepThinkingGrantsAnotherPeriod
- Verify: test testRemainingAndExhaustion
- Verify: test testUnlimited
- Verify: test testChangingBudgetAppliesToSpentTime
- Verify: test testReplaysQuintTracesThroughEngineBudgetLedger

#### Scenario: Back to a finished position

- **WHEN** a position used its 30 s budget and the user steps away and back
- **THEN** analysis stays paused with the budget reason until Keep thinking

### Requirement: Analysis pauses when the Mac is hot or the window is hidden

Live analysis SHALL pause while the app is inactive, the window is hidden or the screen is asleep, and while the Mac is hot or in Low Power Mode unless the user chose to continue; it SHALL resume when the condition clears.

- Implementation: mac/Packages/ChessCore/Sources/ChessCore/EngineConfig.swift
- Implementation: mac/ChessLens/Engine/EngineSettings.swift
- Implementation: mac/ChessLens/Views/EngineSettingsView.swift
- Formal: none (small boolean gates covered by unit tests)
- Verify: test testActivityGate
- Verify: test testPausesWhenHotOrLowPower
- Verify: test testContinueOverridesUntilConditionClears
- Verify: test testResumesWhenCleared
- Verify: test testRoundTrip
- Verify: test testOldSettingsMigrate

#### Scenario: Thermal pressure

- **WHEN** the Mac reports serious thermal state
- **THEN** analysis pauses and resumes once the state clears

### Requirement: Stockfish runs as a sandboxed helper

The bundled Stockfish SHALL run as a separate helper process inside the App Sandbox, and a new search SHALL stop and drain the previous one before starting so stale output never reaches it.

- Implementation: mac/ChessLens/Engine/UCIEngine.swift
- Implementation: mac/ChessLens/Resources/Stockfish.entitlements
- Implementation: mac/scripts/embed-stockfish.sh
- Implementation: mac/scripts/build-stockfish.sh
- Formal: none (process I/O; the parser is unit tested and the drain path is exercised by mac/scripts/check-play-engine.sh)
- Verify: test testBestMove
- Verify: test testIgnoresNonSearchLines
- Verify: test testParseInfoCp

#### Scenario: A new position mid-search

- **WHEN** the user moves while the engine is searching
- **THEN** the old search is stopped and its bestmove read before the new search starts
