import Foundation
import os

let llmLog = Logger(subsystem: "app.chesslens.ChessLens", category: "llm")

struct LLMModel: Sendable, Equatable, Hashable, Identifiable {
    let id: String
    let name: String
}

/// One provider's status from the sidecar.
struct LLMStatus: Sendable, Equatable {
    /// Usable now: signed in, or a key is stored and the provider has not rejected it.
    var ready = false
    /// Account label (usually an email). Never a token or key.
    var account: String?
    var models: [LLMModel] = []
    /// Sidecar error code when the model list could not be fetched ("reconnect-required" means the credential was rejected).
    var error: String?
    /// A sign-in is waiting for a pasted `CODE#STATE` (Claude paste fallback).
    var awaitingCode = false
}

/// Static description of a sidecar provider, from the `providers` command.
struct LLMProviderInfo: Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    /// "oauth", "apiKey" or "both".
    let authKind: String
    let setupText: String
    let setupURL: String
    /// "loopback", "loopback+paste", "device" or "" (key only).
    let flow: String
}

enum LLMError: Error, LocalizedError, Equatable {
    case executableMissing
    case launchFailed(String)
    case terminated
    case canceled
    /// An error reported by the sidecar. `code` is a sidecar error code
    /// (e.g. "reconnect-required", "consent-required", "busy", "storage-unavailable", "unavailable").
    case server(code: String, message: String)

    var errorDescription: String? {
        switch self {
        case .executableMissing: "The AI helper is missing from this build."
        case .launchFailed(let s): "The AI helper could not be started (\(s))."
        case .terminated: "The AI helper stopped unexpectedly."
        case .canceled: "Canceled."
        case .server(_, let m): m
        }
    }

    var needsSignIn: Bool {
        if case .server(let c, _) = self { return c == "reconnect-required" || c == "consent-required" }
        return false
    }
}
