# ai-sidecar Specification

## Purpose

The LLM sidecar process and the vendored BYOS provider adapters (mac/Sidecar).

## Requirements

### Requirement: Credentials stay in the sidecar

API keys and sign-in tokens SHALL be stored only in the Keychain by the sidecar, SHALL be validated with the provider before they are stored, SHALL never be echoed back to the app or appear in error text, and the Swift app SHALL never call the Keychain itself.

- Implementation: mac/Sidecar/src/providers.mjs
- Implementation: mac/Sidecar/src/keyring-shim.mjs
- Implementation: mac/ChessLens/LLM/LLMSidecar.swift
- Implementation: mac/ChessLens/LLM/AIHub.swift
- Implementation: mac/ChessLens/LLM/AIProvidersView.swift
- Implementation: mac/ChessLens/Views/AIProviderChip.swift
- Implementation: mac/ChessLens/LLM/AppleIntelligence.swift
- Implementation: mac/ChessLens/Resources/Sidecar.entitlements
- Implementation: mac/Tools/SidecarSandboxCheck/main.swift
- Implementation: mac/scripts/check-sidecar-sandbox.sh
- Implementation: mac/scripts/embed-sidecar.sh
- Implementation: mac/scripts/build-sidecar.sh
- Implementation: mac/Sidecar/build.mjs
- Formal: none (credential flow over I/O boundaries; covered by sidecar tests with fake providers and a Keychain lint rule)
- Verify: test claudeAPI: key validated against the provider, stored in the vault only, never echoed
- Verify: test claudeAPI: a rejected key is not stored and its text is redacted
- Verify: test publicError redacts secrets and maps statuses
- Verify: test grok: legacy vault OAuth tokens migrate once into grok-local and are deleted

#### Scenario: A rejected key

- **WHEN** the provider answers 401 to a pasted key
- **THEN** the key is not stored and the error text does not contain it

### Requirement: Sidecar stdout carries only protocol frames

The sidecar SHALL write only newline-delimited JSON frames to stdout, all from main.mjs; requests SHALL be validated, a new sign-in SHALL supersede one still waiting, cancel SHALL abort an in-flight completion, and errors SHALL never leak raw exception text.

- Implementation: mac/Sidecar/src/main.mjs
- Implementation: mac/Sidecar/src/server.mjs
- Implementation: mac/Sidecar/src/errors.mjs
- Formal: none (protocol handler over stdio; covered by handler tests and an ESLint rule)
- Verify: test bad requests are rejected
- Verify: test errors never leak raw exception text
- Verify: test cancel aborts an in-flight complete
- Verify: test a new signIn supersedes one still waiting
- Verify: test eslint rule sidecar-stdout rejects the bad fixture and accepts the good one

#### Scenario: An exception inside a provider

- **WHEN** a provider throws with a message containing a token
- **THEN** the error frame carries a mapped code and no raw text

### Requirement: BYOS adapters sign in and stream through the shared core

The vendored BYOS adapters SHALL sign in with each provider's documented flow (OAuth with PKCE, loopback or pasted code, device code, or API key), SHALL share one refresh per credential, SHALL refuse redirects that would forward a key, and SHALL stream completions as deltas.

- Implementation: mac/Sidecar/byos/byos-core/src/chatgpt-responses.ts
- Implementation: mac/Sidecar/byos/byos-core/src/claude-oauth.ts
- Implementation: mac/Sidecar/byos/byos-core/src/claude-request.ts
- Implementation: mac/Sidecar/byos/byos-core/src/codex-client.ts
- Implementation: mac/Sidecar/byos/byos-core/src/credential-mode.ts
- Implementation: mac/Sidecar/byos/byos-core/src/credential-vault.ts
- Implementation: mac/Sidecar/byos/byos-core/src/effort.ts
- Implementation: mac/Sidecar/byos/byos-core/src/index.ts
- Implementation: mac/Sidecar/byos/byos-core/src/link-health.ts
- Implementation: mac/Sidecar/byos/byos-core/src/model-catalog.ts
- Implementation: mac/Sidecar/byos/byos-core/src/model-names.ts
- Implementation: mac/Sidecar/byos/byos-core/src/provider-busy.ts
- Implementation: mac/Sidecar/byos/byos-core/src/provider.ts
- Implementation: mac/Sidecar/byos/byos-core/src/refresh-lock.ts
- Implementation: mac/Sidecar/byos/byos-core/src/repetition.ts
- Implementation: mac/Sidecar/byos/byos-core/src/request-pacer.ts
- Implementation: mac/Sidecar/byos/byos-core/src/sign-in-choice.ts
- Implementation: mac/Sidecar/byos/byos-core/src/storage.ts
- Implementation: mac/Sidecar/byos/byos-core/src/xai-oauth.ts
- Implementation: mac/Sidecar/byos/byos-chatgpt-local/src/errors.ts
- Implementation: mac/Sidecar/byos/byos-chatgpt-local/src/http.ts
- Implementation: mac/Sidecar/byos/byos-chatgpt-local/src/index.ts
- Implementation: mac/Sidecar/byos/byos-chatgpt-local/src/oauth.ts
- Implementation: mac/Sidecar/byos/byos-chatgpt-local/src/storage.ts
- Implementation: mac/Sidecar/byos/byos-claude-local/src/errors.ts
- Implementation: mac/Sidecar/byos/byos-claude-local/src/index.ts
- Implementation: mac/Sidecar/byos/byos-claude-local/src/oauth.ts
- Implementation: mac/Sidecar/byos/byos-claude-local/src/storage.ts
- Implementation: mac/Sidecar/byos/byos-grok-local/src/device.ts
- Implementation: mac/Sidecar/byos/byos-grok-local/src/errors.ts
- Implementation: mac/Sidecar/byos/byos-grok-local/src/index.ts
- Implementation: mac/Sidecar/byos/byos-grok-local/src/storage.ts
- Implementation: mac/Sidecar/byos/byos-providers/src/catalog.ts
- Implementation: mac/Sidecar/byos/byos-providers/src/chat.ts
- Implementation: mac/Sidecar/byos/byos-providers/src/claude-sign-in.ts
- Implementation: mac/Sidecar/byos/byos-providers/src/claude.ts
- Implementation: mac/Sidecar/byos/byos-providers/src/endpoints.ts
- Implementation: mac/Sidecar/byos/byos-providers/src/gemini.ts
- Implementation: mac/Sidecar/byos/byos-providers/src/grok-sign-in.ts
- Implementation: mac/Sidecar/byos/byos-providers/src/huggingface-sign-in.ts
- Implementation: mac/Sidecar/byos/byos-providers/src/index.ts
- Implementation: mac/Sidecar/byos/byos-providers/src/on-device.ts
- Implementation: mac/Sidecar/byos/byos-providers/src/openrouter-sign-in.ts
- Implementation: mac/Sidecar/byos/byos-providers/src/order.ts
- Implementation: mac/Sidecar/byos/byos-providers/src/providers.ts
- Implementation: mac/Sidecar/byos/byos-providers/src/sse.ts
- Implementation: mac/Sidecar/byos/byos-providers/src/xai-responses.ts
- Formal: none (vendored from gm2211/byos, where its own conformance vectors run; here covered through the sidecar tests)
- Verify: test claude (subscription): a busy loopback port falls back to the paste flow, then submitCode finishes
- Verify: test grok: a 401 before the first delta refreshes once and retries; after a delta it does not
- Verify: test streaming adapters forward their own deltas without replay
- Verify: test status when signed out has no models and makes no model call

#### Scenario: A 401 after streaming started

- **WHEN** the provider rejects the token after the first delta
- **THEN** the request fails instead of retrying and duplicating text

### Requirement: BYOS Swift core matches the shared protocol vectors

The vendored BYOS Swift core SHALL build the same OAuth, PKCE and token requests as the TypeScript core, SHALL share one refresh between concurrent callers, SHALL send a key only in its header and SHALL refuse redirects.

- Implementation: mac/Sidecar/byos/byos-core/swift/Sources/ByosCore/ChatGPTOAuth.swift
- Implementation: mac/Sidecar/byos/byos-core/swift/Sources/ByosCore/ChatGPTResponses.swift
- Implementation: mac/Sidecar/byos/byos-core/swift/Sources/ByosCore/ClaudeOAuth.swift
- Implementation: mac/Sidecar/byos/byos-core/swift/Sources/ByosCore/ClaudeRequest.swift
- Implementation: mac/Sidecar/byos/byos-core/swift/Sources/ByosCore/CodexOAuth.swift
- Implementation: mac/Sidecar/byos/byos-core/swift/Sources/ByosCore/CredentialMode.swift
- Implementation: mac/Sidecar/byos/byos-core/swift/Sources/ByosCore/GeminiAPI.swift
- Implementation: mac/Sidecar/byos/byos-core/swift/Sources/ByosCore/GeminiClient.swift
- Implementation: mac/Sidecar/byos/byos-core/swift/Sources/ByosCore/LinkHealth.swift
- Implementation: mac/Sidecar/byos/byos-core/swift/Sources/ByosCore/ModelNames.swift
- Implementation: mac/Sidecar/byos/byos-core/swift/Sources/ByosCore/ProviderBusy.swift
- Implementation: mac/Sidecar/byos/byos-core/swift/Sources/ByosCore/RepetitionTrim.swift
- Implementation: mac/Sidecar/byos/byos-core/swift/Sources/ByosCore/RequestPacer.swift
- Implementation: mac/Sidecar/byos/byos-core/swift/Sources/ByosCore/SignInChoice.swift
- Implementation: mac/Sidecar/byos/byos-core/swift/Sources/ByosCore/SignInMethod.swift
- Implementation: mac/Sidecar/byos/byos-core/swift/Sources/ByosCore/TokenStore.swift
- Implementation: mac/Sidecar/byos/byos-core/swift/Sources/ByosCore/XAIOAuth.swift
- Formal: none (vendored; checked against the shared BYOS conformance vectors)
- Verify: test testPKCEAndAuthorizeURLMatch
- Verify: test testTokenRequestsMatch
- Verify: test testConcurrentRefreshesShareOneRequest
- Verify: test testTheKeyTravelsOnlyInTheHeader
- Verify: test testARedirectIsRefusedAndNothingIsSentOn

#### Scenario: A redirect from the provider

- **WHEN** the key endpoint answers with a redirect
- **THEN** the request fails and nothing is sent to the new location
