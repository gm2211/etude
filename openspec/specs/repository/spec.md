# repository Specification

## Purpose

Repository tooling outside the app: vendoring, infrastructure, the legacy web version and lint.

## Requirements

### Requirement: Re-vendoring BYOS needs an exact commit

scripts/sync-byos.mjs SHALL refuse a branch name, an abbreviated commit, a URL source or extra arguments, and SHALL leave the vendored copy untouched when it refuses.

- Implementation: scripts/sync-byos.mjs
- Implementation: tests/repo/sync-byos.test.mjs
- Formal: none (argument validation covered by tests that run the script)
- Verify: test sync-byos refuses a branch name
- Verify: test sync-byos refuses an abbreviated commit
- Verify: test sync-byos refuses a URL as the source

#### Scenario: A branch name

- **WHEN** the script is called with main
- **THEN** it exits 1 with usage and BYOS_REVISION is unchanged

### Requirement: Repository settings are declared in Terraform

infra/main.tf SHALL declare the public etude repository with squash-only merges and branch deletion on merge, and SHALL not hold a token.

- Implementation: infra/main.tf
- Implementation: tests/repo/infra.test.mjs
- Formal: none (declarative configuration checked by a test over the file)
- Verify: test infra declares the etude repository as public with squash-only merges
- Verify: test infra keeps the GitHub token out of the configuration

#### Scenario: A merge commit setting

- **WHEN** allow_merge_commit is changed to true
- **THEN** the test fails

### Requirement: Browser version runs the bundled Stockfish

The legacy web version SHALL start the bundled single-threaded Stockfish build in a Worker, and that build SHALL answer a UCI session with a legal best move.

- Implementation: web/index.html
- Implementation: web/engine/stockfish-18-lite-single.js
- Implementation: tests/repo/web-engine.test.mjs
- Formal: none (an upstream engine build exercised end to end)
- Verify: test web/index.html starts the engine from the bundled single-threaded build
- Verify: test the bundled Stockfish answers uci, isready and a fixed-depth search

#### Scenario: A short search

- **WHEN** the engine is asked for depth 6 after 1. e4
- **THEN** it prints a bestmove

### Requirement: Verification tools are pinned and found from the links

formal/install-tools.sh SHALL install exactly the verification tools that the OpenSpec links and .ael need, SHALL download only through helpers that reject a checksum mismatch, and scripts/test.sh SHALL write every JUnit report the gate reads.

- Implementation: formal/install-tools.sh
- Implementation: openspec/config.yaml
- Implementation: scripts/test.sh
- Implementation: tests/repo/specify-tooling.test.mjs
- Formal: none (tooling scripts checked by tests that run them)
- Verify: test install-tools --check names exactly the tools the specs and .ael link
- Verify: test install-tools downloads only through its checksum-verifying helpers

#### Scenario: A Lean link is added

- **WHEN** a requirement gains a Formal: lean link
- **THEN** install-tools --check names lean as well

### Requirement: Lint rules enforce project properties

The project lint run SHALL fail on a Keychain call in the app, a process spawned outside the known helpers, a build script that does not fail fast, or a stdout write in the sidecar outside main.mjs; each rule SHALL have a failing and a passing fixture.

- Implementation: eslint.config.mjs
- Implementation: lint/test-eslint-rules.mjs
- Implementation: lint/fixtures/sidecar-stdout/bad.mjs
- Implementation: lint/fixtures/sidecar-stdout/good.mjs
- Implementation: scripts/lint.sh
- Implementation: tests/repo/lint-rules.test.mjs
- Formal: none (lint configuration; ast-grep rules are checked by ast-grep test in CI, the ESLint rule by a fixture test)
- Verify: test eslint rule sidecar-stdout rejects the bad fixture and accepts the good one

#### Scenario: A console.log in server.mjs

- **WHEN** server.mjs calls console.log
- **THEN** ESLint reports the requirement name
