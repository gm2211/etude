# board-vision Specification

## Purpose

Reading a chess position from a screenshot, on device.

## Requirements

### Requirement: Screenshot import reads the position

Screenshot import SHALL locate the board, classify each square with the on-device PieceNet model, detect orientation and the last move, validate the position and reject images without a board; the shipped model SHALL match the training output.

- Implementation: mac/Packages/BoardVision/Sources/BoardVision/BoardLocator.swift
- Implementation: mac/Packages/BoardVision/Sources/BoardVision/BoardVision.swift
- Implementation: mac/Packages/BoardVision/Sources/BoardVision/LastMoveDetector.swift
- Implementation: mac/Packages/BoardVision/Sources/BoardVision/OrientationDetector.swift
- Implementation: mac/Packages/BoardVision/Sources/BoardVision/PieceNet.swift
- Implementation: mac/Packages/BoardVision/Sources/BoardVision/PositionValidator.swift
- Implementation: mac/Packages/BoardVision/Sources/BoardVision/RasterImage.swift
- Implementation: mac/Packages/BoardVision/Sources/BoardVision/RecognitionPipeline.swift
- Implementation: mac/Packages/BoardVision/Sources/BoardVision/SquareClassifier.swift
- Implementation: mac/ChessLens/Model/ImportModel.swift
- Implementation: mac/ChessLens/Model/PendingImport.swift
- Implementation: mac/ChessLens/Model/AppModel+Drop.swift
- Implementation: mac/ChessLens/Views/ImportSheet.swift
- Implementation: mac/ChessLens/Views/ImportConfirmCard.swift
- Formal: none (a learned classifier; checked against rendered and real screenshots and a parity fixture)
- Verify: test testSyntheticWhiteAtBottomWithLabels
- Verify: test testSyntheticFlippedNoLabels
- Verify: test testRejectsImageWithoutBoard
- Verify: test testRealFlippedEndgameScreenshot
- Verify: test testPieceNetParity

#### Scenario: A screenshot with no board

- **WHEN** the image does not contain a chess board
- **THEN** import reports that no board was found

### Requirement: Training data and the shipped model stay in parity

The training tools SHALL render labelled boards from the bundled piece sets and the Modal training SHALL export weights whose outputs match the Swift PieceNet on the parity fixture.

- Implementation: mac/Tools/TrainBoardModel/Sources/TrainBoardModel/Dataset.swift
- Implementation: mac/Tools/TrainBoardModel/Sources/TrainBoardModel/Dump.swift
- Implementation: mac/Tools/TrainBoardModel/Sources/TrainBoardModel/MemoryGuard.swift
- Implementation: mac/Tools/TrainBoardModel/Sources/TrainBoardModel/PieceLibrary.swift
- Implementation: mac/Tools/TrainBoardModel/Sources/TrainBoardModel/SampleRenderer.swift
- Implementation: mac/Tools/TrainBoardModel/Sources/TrainBoardModel/SetSheet.swift
- Implementation: mac/Tools/TrainBoardModel/Sources/TrainBoardModel/Themes.swift
- Implementation: mac/Tools/TrainBoardModel/Sources/TrainBoardModel/Trainer.swift
- Implementation: mac/Tools/TrainBoardModel/Sources/TrainBoardModel/main.swift
- Implementation: mac/Tools/TrainBoardModel/modal/piecenet.py
- Implementation: mac/Tools/TrainBoardModel/modal/train_sweep.py
- Implementation: mac/scripts/gen-assets.py
- Implementation: mac/Packages/BoardVision/Tests/BoardVisionTests/Fixtures/Parity/parity.u8
- Implementation: mac/Packages/BoardVision/Tests/BoardVisionTests/Fixtures/Parity/parity_probs.f32
- Formal: none (numeric parity is checked against a fixture exported by the training code)
- Verify: test testPieceNetParity

#### Scenario: Weights exported by training

- **WHEN** the parity fixture produced by piecenet.py is run through the Swift model
- **THEN** the class probabilities match within tolerance
