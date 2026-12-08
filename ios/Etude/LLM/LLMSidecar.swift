import Foundation

// iOS counterpart of mac/ChessLens/LLM/LLMSidecar.swift (same API). There is no Node sidecar on iOS: the providers
// run in process. STUB: until mac/Packages/BYOSKit is wired in, every provider reports "not available".

actor LLMSidecar {
    static let shared = LLMSidecar()

    private static let unavailable = LLMError.server(code: "unavailable", message: "AI providers are not available in this build yet.")

    func providers() async throws -> [LLMProviderInfo] { [] }

    func status(provider: String) async throws -> LLMStatus {
        LLMStatus(ready: false, account: nil, models: [], error: nil, awaitingCode: false)
    }

    func signIn(provider: String, apiKey: String? = nil, paste: Bool = false,
                onURL: @escaping @Sendable (URL, String?) -> Void = { _, _ in }) async throws -> LLMStatus {
        throw Self.unavailable
    }

    func submitCode(provider: String, code: String) async throws -> LLMStatus { throw Self.unavailable }

    func signOut(provider: String) async throws {}

    func keychainWorks() async throws -> Bool { false }

    nonisolated func complete(provider: String, model: String? = nil, system: String, prompt: String, maxTokens: Int? = nil,
                              onThinking: (@Sendable () -> Void)? = nil) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish(throwing: Self.unavailable) }
    }

    func shutdown() {}
}
