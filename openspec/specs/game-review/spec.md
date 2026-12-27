# game-review Specification

## Purpose

Full-game review: critical moments, tactic tags and the AI commentary grounded in engine lines.

## Requirements

### Requirement: Critical moments come from the engine evaluation

Game review SHALL pick critical moments for both sides from evaluation swings, label them with win-percent bands and tactic tags, and SHALL not call an exchange that is won back a sacrifice.

- Implementation: mac/Packages/ChessCore/Sources/ChessCore/MomentPicker.swift
- Implementation: mac/Packages/ChessCore/Sources/ChessCore/BetterMove.swift
- Implementation: mac/Packages/ChessCore/Sources/ChessCore/LineTags.swift
- Implementation: mac/Packages/ChessCore/Sources/ChessCore/MoveFeatures.swift
- Implementation: mac/Packages/ChessCore/Sources/ChessCore/Phases.swift
- Implementation: mac/ChessLens/Model/ReviewModel.swift
- Implementation: mac/ChessLens/Views/ReviewSummary.swift
- Implementation: mac/ChessLens/Views/ReviewLines.swift
- Implementation: mac/ChessLens/Views/MomentAnnotation.swift
- Implementation: mac/ChessLens/Views/ClassBadge.swift
- Formal: none (classification over concrete games; covered by unit tests with known games)
- Verify: test testPickOrderMergeAndBothSides
- Verify: test testExchangeWonBackIsNoSacrifice
- Verify: test testBands
- Verify: test testHangingPiece
- Verify: test testDefendedEvenTradeIsNotHanging
- Verify: test testFork
- Verify: test testPhaseReport

#### Scenario: A defended trade

- **WHEN** a piece is traded for an equal defended piece
- **THEN** it is not tagged as hanging

### Requirement: AI commentary is grounded in engine lines

AI commentary, summaries and coaching SHALL cite only moves that exist in the game or the engine lines, SHALL prune unsupported claims and SHALL fall back to plain text when the model answer is malformed.

- Implementation: mac/Packages/ChessCore/Sources/ChessCore/Grounding.swift
- Implementation: mac/Packages/ChessCore/Sources/ChessCore/AIResponses.swift
- Implementation: mac/Packages/ChessCore/Sources/ChessCore/CoachPrompt.swift
- Implementation: mac/Packages/ChessCore/Sources/ChessCore/SummaryPrompt.swift
- Implementation: mac/ChessLens/LLM/AICommentary.swift
- Implementation: mac/ChessLens/LLM/AISummary.swift
- Implementation: mac/ChessLens/Views/AIFailureView.swift
- Formal: none (text grounding over concrete answers; covered by unit tests)
- Verify: test testUnsupportedAndPrune
- Verify: test testCitations
- Verify: test testGameLessonGrounded
- Verify: test testMomentLessonPlainFallback
- Verify: test testPromptContents
- Verify: test testFullPrompt

#### Scenario: A cited move that never happened

- **WHEN** the model cites a move that is not in the game or the lines
- **THEN** the citation is removed

### Requirement: Ask answers never contradict the engine verdict

Answers to the user's questions SHALL be checked against the engine verdict and material, SHALL get a corrective note when they contradict it, and moves the user names that are illegal SHALL get a helpful note.

- Implementation: mac/Packages/ChessCore/Sources/ChessCore/AskGrounding.swift
- Implementation: mac/Packages/ChessCore/Sources/ChessCore/AskNamedMoves.swift
- Implementation: mac/Packages/ChessCore/Sources/ChessCore/AskPrompt.swift
- Implementation: mac/Packages/ChessCore/Sources/ChessCore/EngineTool.swift
- Implementation: mac/ChessLens/LLM/AskAI.swift
- Implementation: mac/ChessLens/LLM/AIEngineTool.swift
- Implementation: mac/ChessLens/Model/AppModel+Ask.swift
- Implementation: mac/ChessLens/Views/AskPanel.swift
- Formal: none (pattern checks over concrete answers; covered by the regression cases from the bug report)
- Verify: test testContradictionsFromTheBugReport
- Verify: test testConsistentAnswersPass
- Verify: test testCorrectiveNote
- Verify: test testIllegalNamedMoveGetsHelpfulNote
- Verify: test testParseRequests
- Verify: test testResolve
- Verify: test testHistoryTruncation

#### Scenario: The model says the losing side is better

- **WHEN** the engine has White clearly ahead and the answer says Black is better
- **THEN** a corrective note is added

### Requirement: Stalled AI streams time out

An AI request SHALL fail with a clear message when no first chunk arrives in time, when the stream stalls mid-answer or when the overall cap is reached, SHALL cancel the upstream request, and batch restarts SHALL keep finished notes.

- Implementation: mac/Packages/ChessCore/Sources/ChessCore/AITimeout.swift
- Formal: none (timing behaviour covered by tests with short real-time windows)
- Verify: test testSilentStreamTimesOutAndCancelsUpstream
- Verify: test testMidStreamStallFailsEvenAfterALongFirstChunkWindow
- Verify: test testOverallCapStopsATrickle
- Verify: test testSlowButSteadyStreamIsNotInactive
- Verify: test testRestartKeepsSucceededNotes

#### Scenario: A stream that goes silent

- **WHEN** tokens stop arriving mid-answer
- **THEN** the request fails with the stall message and upstream is cancelled
