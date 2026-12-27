# lessons Specification

## Purpose

Narrated lessons and game videos built from the review.

## Requirements

### Requirement: Lessons follow the game

A lesson SHALL present its concepts in game order with the intro first and the outro last, SHALL not duplicate the turning point, and SHALL drop steps that are not grounded in the game.

- Implementation: mac/Packages/ChessCore/Sources/ChessCore/LessonPlaylist.swift
- Implementation: mac/Packages/ChessCore/Sources/ChessCore/LessonStory.swift
- Implementation: mac/Packages/ChessCore/Sources/ChessCore/StoryBeats.swift
- Implementation: mac/Packages/ChessCore/Sources/ChessCore/BeatScript.swift
- Implementation: mac/ChessLens/Model/AppModel+Lesson.swift
- Implementation: mac/ChessLens/Model/LessonPlayer.swift
- Implementation: mac/ChessLens/Views/LessonPlayerBar.swift
- Implementation: mac/ChessLens/Views/NarrationViews.swift
- Formal: none (ordering over concrete lessons; covered by unit tests)
- Verify: test testConceptsFollowTheGame
- Verify: test testTurningPointNotDuplicatedAndIdenticalDeduped
- Verify: test testOrderTiesIntroOutro
- Verify: test testEmptyLessonAndUngroundedSteps
- Verify: test testGroundedBeatsOrderPruneAndDrop
- Verify: test testFallbackFromMoments

#### Scenario: An ungrounded step

- **WHEN** the model returns a step about a move that is not in the game
- **THEN** the step is dropped

### Requirement: Game videos keep spoken moves legal

Video scripts SHALL keep the moves they speak, SHALL cut an excursion at its first illegal move, SHALL order intro, segments, questions and outro, and the script writer SHALL be a fixed point on a clean game.

- Implementation: mac/Packages/ChessCore/Sources/ChessCore/VideoCues.swift
- Implementation: mac/Packages/ChessCore/Sources/ChessCore/VideoScript.swift
- Implementation: mac/Packages/ChessCore/Sources/ChessCore/SceneWriter.swift
- Implementation: mac/Packages/ChessCore/Sources/ChessCore/ScriptPrompt.swift
- Implementation: mac/Packages/ChessCore/Sources/ChessCore/ScriptWriter.swift
- Implementation: mac/ChessLens/Model/GameVideo.swift
- Implementation: mac/ChessLens/Model/VideoPlan.swift
- Implementation: mac/ChessLens/Model/AppModel+Video.swift
- Implementation: mac/ChessLens/LLM/AIVideoScript.swift
- Implementation: mac/ChessLens/Views/VideoCaption.swift
- Implementation: mac/ChessLens/Views/VideoCard.swift
- Implementation: mac/ChessLens/Views/VideoOverlay.swift
- Implementation: mac/ChessLens/Views/VideoPlayerBar.swift
- Formal: none (script transforms over concrete games; covered by unit tests)
- Verify: test testExcursionTruncatesAtIllegalMoveAndUsesUCI
- Verify: test testScriptWriterOnOperaGameIsFixedPoint
- Verify: test testWhatIfOrderAndChapters
- Verify: test testIntroOutroAndQuickSegment
- Verify: test testGroundingKeepsScriptMovesAndSpokenMoves
- Verify: test testErrorSceneFollowsTheVideoOrder

#### Scenario: An illegal move in a what-if line

- **WHEN** the model writes a variation whose third move is illegal
- **THEN** the variation stops before that move
