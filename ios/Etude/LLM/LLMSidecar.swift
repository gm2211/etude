import Foundation
import BYOSKit

// iOS counterpart of mac/ChessLens/LLM/LLMSidecar.swift, with the same API. iOS has no Node sidecar: BYOSKit runs
// the providers in process (OAuth sign-in, Keychain-held tokens, model lists, streaming answers).

actor LLMSidecar {
    static let shared = LLMSidecar()

    /// Tokens and keys live in the Keychain, one record per provider.
    private let hub = BYOSHub(configuration: BYOSConfiguration(secretStore: KeychainSecretStore()))

    func providers() async throws -> [LLMProviderInfo] {
        await hub.providers().map {
            LLMProviderInfo(id: $0.id, name: $0.name, authKind: $0.authKind, setupText: $0.setupText,
                            setupURL: $0.setupURL, flow: $0.flow)
        }
    }

    func status(provider: String) async throws -> LLMStatus {
        do { return Self.status(try await hub.status(provider: provider)) } catch { throw Self.map(error) }
    }

    func signIn(provider: String, apiKey: String? = nil, paste: Bool = false,
                onURL: @escaping @Sendable (URL, String?) -> Void = { _, _ in }) async throws -> LLMStatus {
        do {
            return Self.status(try await hub.signIn(provider: provider, apiKey: apiKey, paste: paste, onURL: onURL))
        } catch { throw Self.map(error) }
    }

    func submitCode(provider: String, code: String) async throws -> LLMStatus {
        do { return Self.status(try await hub.submitCode(provider: provider, code: code)) } catch { throw Self.map(error) }
    }

    func signOut(provider: String) async throws {
        do { try await hub.signOut(provider: provider) } catch { throw Self.map(error) }
    }

    func keychainWorks() async throws -> Bool { await hub.keychainWorks() }

    nonisolated func complete(provider: String, model: String? = nil, system: String, prompt: String, maxTokens: Int? = nil,
                              onThinking: (@Sendable () -> Void)? = nil) -> AsyncThrowingStream<String, Error> {
        let upstream = hub.complete(provider: provider, model: model, system: system, prompt: prompt,
                                    maxTokens: maxTokens, onThinking: onThinking)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await chunk in upstream { continuation.yield(chunk) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: Task.isCancelled ? LLMError.canceled : Self.map(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func shutdown() {}

    private static func status(_ s: BYOSStatus) -> LLMStatus {
        LLMStatus(ready: s.ready, account: s.account, models: s.models.map { LLMModel(id: $0.id, name: $0.name) },
                  error: s.error, awaitingCode: s.awaitingCode)
    }

    private static func map(_ error: Error) -> LLMError {
        if let e = error as? LLMError { return e }
        if error is CancellationError { return .canceled }
        if let e = error as? BYOSError {
            return e.code == "canceled" ? .canceled : .server(code: e.code, message: e.message)
        }
        return .server(code: "unavailable", message: error.localizedDescription)
    }
}
