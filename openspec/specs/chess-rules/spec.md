# chess-rules Specification

## Purpose

Chess rules, notation and the move tree that every other feature builds on (ChessCore).

## Requirements

### Requirement: Legal moves follow the rules of chess

Move generation SHALL produce exactly the legal moves of a position, including castling, en passant and promotion, and SAN and FEN SHALL round-trip.

- Implementation: mac/Packages/ChessCore/Sources/ChessCore/Position.swift
- Implementation: mac/Packages/ChessCore/Sources/ChessCore/Types.swift
- Implementation: mac/Packages/ChessCore/Sources/ChessCore/SAN.swift
- Implementation: mac/Packages/ChessCore/Sources/ChessCore/PieceMotion.swift
- Implementation: mac/ChessLens/Views/BoardView.swift
- Implementation: mac/ChessLens/Model/PieceLayout.swift
- Implementation: mac/ChessLens/Views/MiniBoard.swift
- Formal: none (exhaustive perft node counts against published reference values check move generation; a model would duplicate the rules)
- Verify: test testKiwipete
- Verify: test testPosition6
- Verify: test testCannotCastleThroughCheck
- Verify: test testFENRoundTrip
- Verify: test testInvalidFEN

#### Scenario: Kiwipete perft

- **WHEN** the Kiwipete position is searched to a fixed depth
- **THEN** the node count equals the published perft value

### Requirement: PGN import and export round-trip

PGN import SHALL keep moves, variations, comments and NAGs, SHALL report an illegal move with its location instead of dropping it, and export SHALL reproduce an equivalent game.

- Implementation: mac/Packages/ChessCore/Sources/ChessCore/PGN.swift
- Implementation: mac/Packages/ChessCore/Sources/ChessCore/Game.swift
- Implementation: mac/ChessLens/Views/MoveListView.swift
- Formal: none (parser behaviour over text; covered by round-trip and malformed-input tests)
- Verify: test testOperaRoundTrip
- Verify: test testVariationsAndNAGs
- Verify: test testIllegalMoveReportsIssue
- Verify: test testMultipleGames
- Verify: test testLichessEvalCommentsParse

#### Scenario: Illegal move in a PGN

- **WHEN** a PGN contains a move that is illegal in its position
- **THEN** the import reports an issue naming that move and keeps the moves before it

### Requirement: Game links are recognised

A pasted lichess, chess.com or chessgames.com game link SHALL be recognised and anything else SHALL be treated as generic or rejected, never misread as a game id.

- Implementation: mac/Packages/ChessCore/Sources/ChessCore/GameLink.swift
- Implementation: mac/Packages/ChessCore/Sources/ChessCore/ChessComGame.swift
- Formal: none (finite URL classification; covered by table tests)
- Verify: test testLichessGame
- Verify: test testLichessNonGamePagesAreGeneric
- Verify: test testChessCom
- Verify: test testDecodeRejectsGarbage
- Verify: test testMalformedAndIllegal

#### Scenario: A lichess study page

- **WHEN** the link is a lichess page that is not a game
- **THEN** it is classified as generic

### Requirement: Line navigation keeps the shown line

Moving through the move tree SHALL follow the line the user is on, cycling siblings and falling back to the main line only when the shown line ends, and clearing side lines SHALL keep the main line.

- Implementation: mac/Packages/ChessCore/Sources/ChessCore/LineNavigation.swift
- Implementation: mac/ChessLens/Views/InspectorPanel.swift
- Formal: none (tree navigation is covered by unit tests over concrete trees)
- Verify: test testDisplayLineFollowsTipAndFallsBackToMainline
- Verify: test testSiblingCyclingWraps
- Verify: test testLocateMovesSurvivesDelete
- Verify: test testClearSideLinesKeepsMainLineAndRemaps

#### Scenario: Delete a variation

- **WHEN** a side line is deleted while another line is shown
- **THEN** the shown line is still located

### Requirement: Play mode ends games by the rules

Play against the engine SHALL end on checkmate, stalemate, threefold repetition, the fifty-move rule or insufficient material, and SHALL give the engine the history since the last irreversible move.

- Implementation: mac/Packages/ChessCore/Sources/ChessCore/PlayRules.swift
- Implementation: mac/ChessLens/Model/PlaySession.swift
- Implementation: mac/ChessLens/Model/AppModel+Play.swift
- Implementation: mac/ChessLens/Views/PlayViews.swift
- Implementation: mac/Tools/PlayEngineCheck/main.swift
- Implementation: mac/scripts/check-play-engine.sh
- Formal: none (finite rule checks over concrete positions)
- Verify: test testCheckmateAndStalemate
- Verify: test testThreefoldRepetition
- Verify: test testInsufficientAndFiftyMove
- Verify: test testEngineHistoryStartsAtLastIrreversibleMove
- Verify: test testStaleNodeIdsAreSafe

#### Scenario: Threefold repetition

- **WHEN** the same position occurs for the third time with the same side to move
- **THEN** the game ends as a draw

### Requirement: Engine arrows never overlap

Board arrows SHALL keep only the best move when several moves share a target or are collinear from one origin, and SHALL draw knight moves as an L.

- Implementation: mac/Packages/ChessCore/Sources/ChessCore/ArrowGeometry.swift
- Implementation: mac/ChessLens/Views/ArrowPainter.swift
- Implementation: mac/ChessLens/Views/ArrowHoverLabel.swift
- Implementation: mac/ChessLens/Views/EvalBar.swift
- Formal: none (pure geometry covered by unit tests)
- Verify: test testSharedTargetKeepsOnlyBest
- Verify: test testCollinearSameOriginKeepsBestAndMarksOther
- Verify: test testKnightShapeIsLShaped

#### Scenario: Two lines target one square

- **WHEN** two engine lines end on the same square
- **THEN** only the better line draws an arrow
