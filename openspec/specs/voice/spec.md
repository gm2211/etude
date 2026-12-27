# voice Specification

## Purpose

Lesson narration: system voices and the optional Kokoro voice.

## Requirements

### Requirement: Narration uses the best installed English voice

Narration SHALL pick the best installed English system voice (Premium over Enhanced over Standard, then the user's English variant, then US English, then Ava), SHALL never pick novelty voices, and SHALL fall back to the system voice when Kokoro is missing or fails.

- Implementation: mac/Packages/VoiceKit/Sources/VoiceKit/SystemVoicePicker.swift
- Implementation: mac/ChessLens/Narration/Narrator.swift
- Implementation: mac/ChessLens/Narration/SystemNarrator.swift
- Implementation: mac/ChessLens/Narration/VoiceLibrary.swift
- Formal: none (ranking over concrete voice lists; covered by unit tests)
- Verify: test premiumBeatsEnhancedBeatsStandard
- Verify: test onlyEnglishNarrationVoices
- Verify: test prefersTheUsersEnglishThenUSThenAva
- Verify: test groupsByQualityPremiumFirst

#### Scenario: Only a novelty voice is premium

- **WHEN** the only Premium voice is a novelty voice
- **THEN** an English Enhanced voice is picked instead

### Requirement: Kokoro download is verified before it is installed

The Kokoro download SHALL be checked against its pinned SHA-256 before unpacking, SHALL install only the files the voice needs in one step, and any failure or cancel SHALL leave nothing behind.

- Implementation: mac/Packages/VoiceKit/Sources/VoiceKit/KokoroInstaller.swift
- Implementation: mac/Packages/VoiceKit/Sources/VoiceKit/KokoroStore.swift
- Implementation: mac/Packages/VoiceKit/Sources/voice-install/main.swift
- Implementation: mac/Tools/VoiceInstallSandboxCheck/main.swift
- Implementation: mac/scripts/check-voice-install-sandbox.sh
- Implementation: mac/scripts/fetch-kokoro.sh
- Formal: none (file-system effects covered by install tests in temporary directories)
- Verify: test checksumMismatchInstallsNothing
- Verify: test archiveMissingAFileIsRejected
- Verify: test cancellingStopsTheInstall
- Verify: test installsOnlyTheNeededFiles
- Verify: test leftoversAreCleaned
- Verify: test pinnedAssetMatchesFetchScript

#### Scenario: A corrupted download

- **WHEN** the archive SHA-256 does not match the pin
- **THEN** nothing is installed and the error says why

### Requirement: Kokoro narration speaks sentence by sentence

Kokoro narration SHALL split text into sentences, glue short fragments and cut a long first sentence at a clause, so the first chunk plays while the rest is synthesised.

- Implementation: mac/Packages/KokoroTTS/Sources/KokoroTTS/KokoroEngine.swift
- Implementation: mac/Packages/KokoroTTS/Sources/KokoroTTS/KokoroVoice.swift
- Implementation: mac/Packages/KokoroTTS/Sources/KokoroTTS/SentenceSplitter.swift
- Implementation: mac/Packages/KokoroTTS/Sources/KokoroTTS/WAV.swift
- Implementation: mac/Packages/KokoroTTS/Sources/kokoro-check/main.swift
- Implementation: mac/Packages/KokoroTTS/Sources/CSherpaOnnx/shim.c
- Implementation: mac/Packages/KokoroTTS/Sources/CSherpaOnnx/include/sherpa-onnx-c-api.h
- Implementation: mac/Packages/KokoroTTS/Sources/CSherpaOnnx/include/module.modulemap
- Implementation: mac/ChessLens/Narration/KokoroNarrator.swift
- Implementation: mac/scripts/check-kokoro.sh
- Formal: none (text splitting covered by unit tests; synthesis is checked by mac/scripts/check-kokoro.sh)
- Verify: test splitsSentences
- Verify: test gluesShortFragments
- Verify: test cutsLongFirstSentenceAtClause
- Verify: test keepsTextWithoutPunctuation

#### Scenario: A long first sentence

- **WHEN** the first sentence has a clause break
- **THEN** the first chunk ends at the clause
