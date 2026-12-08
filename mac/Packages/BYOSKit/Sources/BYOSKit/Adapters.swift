import Foundation

/// One provider as the hub drives it (the sidecar's adapter shape in providers.mjs).
protocol ProviderAdapter: Sendable {
    var meta: BYOSProviderInfo { get }
    /// Sign-in state without the model list (the hub adds it).
    func status() async throws -> (ready: Bool, account: String?)
    /// Always live from the provider.
    func listModels() async throws -> [BYOSModel]
    /// Returns true when a pasted code is now awaited. `emit` reports a URL to open (and a device user code).
    func signIn(apiKey: String?, paste: Bool, emit: @escaping @Sendable (String, String?) -> Void) async throws -> Bool
    var acceptsCode: Bool { get }
    func submitCode(_ code: String) async throws
    func signOut() async throws
    /// `streamed` false means the text arrives only at the end (the hub replays it in chunks).
    func complete(model: String, system: String, prompt: String, maxTokens: Int?, onDelta: @escaping @Sendable (String) -> Void,
                  onThinking: @escaping @Sendable () -> Void) async throws -> (text: String, streamed: Bool)
}

extension ProviderAdapter {
    var acceptsCode: Bool { false }
    func submitCode(_ code: String) async throws { throw BYOSError.badRequest("this provider has no paste-code sign-in") }
}

/// maxTokens as a length hint in the system prompt, for providers without a usable token cap.
func lengthHint(_ system: String, _ max: Int?) -> String {
    guard let max else { return system }
    return JS.trim("\(system)\n\nKeep the answer under about \(max) tokens.")
}

enum PublicErrors {
    /// Any thrown value as an error that is safe to show (the sidecar's publicError): the kind comes from the
    /// provider error classification; provider text is shown only after redaction, capped at 200 characters.
    static func from(_ e: Error, secrets: [String] = [], who: String = "The provider") -> BYOSError {
        if Task.isCancelled { return .canceled }
        if let f = e as? any FixedTextError, f.code == "canceled" { return .canceled }
        if let b = e as? BYOSError { return b.code == "canceled" ? .canceled : b }
        if let s = e as? any SafeError { return BYOSError(code: s.code, message: s.message) }
        let kind = ProviderErrors.classify(e)
        if kind == .aborted { return .canceled }
        var msg = ""
        if let p = e as? ProviderRequestError {
            msg = JS.prefixUTF16(JS.collapseWhitespace(ProviderErrors.redact(p.message, secrets)), 200)
        }
        if kind == .auth || (e as? ProviderRequestError)?.openRouterAuth == true {
            return BYOSError(code: "reconnect-required", message: msg.isEmpty ? "\(who) rejected the credential." : msg)
        }
        if kind == .quota { return BYOSError(code: "quota", message: msg.isEmpty ? "\(who) usage is limited." : msg) }
        return BYOSError(code: "unavailable", message: msg.isEmpty ? "\(who) is unavailable. Try again later." : msg)
    }

    static let grokCodes = ["reconnect-required": "reconnect-required", "canceled": "canceled", "declined": "auth-failed", "expired": "auth-failed",
                            "auth-failed": "auth-failed", "invalid-response": "auth-failed", "storage-unavailable": "unavailable",
                            "unavailable": "unavailable", "busy": "unavailable"]

    /// A Grok client error (fixed, safe text) as a public error.
    static func grok(_ e: GrokError) -> BYOSError {
        let code = grokCodes[e.code] ?? "unavailable"
        return code == "canceled" ? .canceled : BYOSError(code: code, message: e.message)
    }

    /// The outermost mapping: anything not already public is shown as an opaque failure.
    static func publicize(_ e: Error) -> BYOSError {
        if e is CancellationError { return .canceled }
        if let b = e as? BYOSError { return b.code == "canceled" ? .canceled : b }
        if let f = e as? any FixedTextError {
            if f.code == "canceled" { return .canceled }
            if let s = f as? any SafeError { return BYOSError(code: s.code, message: s.message) }
            return BYOSError(code: f.code, message: BYOSError.opaque.message)
        }
        return .opaque
    }
}

// MARK: ChatGPT

struct ChatGPTAdapter: ProviderAdapter {
    let client: ChatGPTClient
    let meta = BYOSProviderInfo(id: "chatgpt", name: "ChatGPT", authKind: "oauth",
                                setupText: "Uses your ChatGPT plan. Sign-in tokens stay in your Keychain.", setupURL: "", flow: "loopback")

    func status() async throws -> (ready: Bool, account: String?) {
        let s = try await client.status()
        return (s.connected && s.planEnabled, s.account?.label)
    }

    func listModels() async throws -> [BYOSModel] { try await client.listModels() }

    func signIn(apiKey: String?, paste: Bool, emit: @escaping @Sendable (String, String?) -> Void) async throws -> Bool {
        let s = try await client.status()
        // Reconnect the saved registration instead of piling up new ones.
        _ = try await client.signIn(accountId: s.account?.id, enablePlan: true) { emit($0, nil) }
        return false
    }

    func signOut() async throws { try await client.disconnect() }

    func complete(model: String, system: String, prompt: String, maxTokens: Int?, onDelta: @escaping @Sendable (String) -> Void,
                  onThinking: @escaping @Sendable () -> Void) async throws -> (text: String, streamed: Bool) {
        // No token cap on this endpoint, so maxTokens goes to the model as a length hint.
        let instructions = lengthHint(system, maxTokens)
        let text = try await client.generate(model: model, input: prompt, instructions: instructions.isEmpty ? nil : instructions,
                                             onProgress: { _ in onThinking() })
        return (text, false)
    }
}

// MARK: Claude subscription

struct ClaudeAdapter: ProviderAdapter {
    let client: ClaudeClient
    let meta = BYOSProviderInfo(id: "claude", name: "Claude", authKind: "oauth",
                                setupText: "Uses your Claude Pro or Max plan. Sign-in tokens stay in your Keychain.", setupURL: "", flow: "loopback+paste")

    func status() async throws -> (ready: Bool, account: String?) {
        let s = try await client.status()
        return (s.connected, s.label)
    }

    func listModels() async throws -> [BYOSModel] { try await client.listModels() }

    func signIn(apiKey: String?, paste: Bool, emit: @escaping @Sendable (String, String?) -> Void) async throws -> Bool {
        if !paste {
            do {
                _ = try await client.signIn { emit($0, nil) }
                return false
            } catch let e as ClaudeError where e.code == "port-in-use" {}
        }
        // Fallback: the console page shows a CODE#STATE string to paste back (submitCode).
        emit(client.beginPasteSignIn(), nil)
        return true
    }

    var acceptsCode: Bool { true }
    func submitCode(_ code: String) async throws { _ = try await client.completePasteSignIn(code) }
    func signOut() async throws { try await client.disconnect() }

    func complete(model: String, system: String, prompt: String, maxTokens: Int?, onDelta: @escaping @Sendable (String) -> Void,
                  onThinking: @escaping @Sendable () -> Void) async throws -> (text: String, streamed: Bool) {
        let text = try await client.generate(model: model, input: prompt, instructions: system.isEmpty ? nil : system, maxTokens: maxTokens,
                                             onText: onDelta)
        return (text, true)
    }
}

// MARK: Key providers (Grok also signs in with its subscription)

struct KeyRecord: Codable, Sendable, Equatable {
    let kind: String
    let key: String
}

struct KeyedAdapter: ProviderAdapter {
    let meta: BYOSProviderInfo
    let provider: any KeyProvider
    let store: any BYOSSecretStore
    /// Grok only: the subscription client beside the pasted key.
    let grok: GrokClient?

    init(id: String, name: String, authKind: String, setupText: String, setupURL: String, provider: any KeyProvider,
         store: any BYOSSecretStore, grok: GrokClient? = nil) {
        meta = BYOSProviderInfo(id: id, name: name, authKind: authKind, setupText: setupText, setupURL: setupURL, flow: grok != nil ? "device" : "")
        self.provider = provider
        self.store = store
        self.grok = grok
    }

    var name: String { meta.name }
    var vaultKey: String { "ai.\(meta.id)" }

    private func read() async throws -> KeyRecord? {
        let raw: String?
        do { raw = try await store.get(vaultKey) } catch { throw BYOSError(code: "storage-unavailable", message: "Credentials could not be read from the Keychain.") }
        guard let raw, let r = try? JSONDecoder().decode(KeyRecord.self, from: Data(raw.utf8)) else { return nil }
        return r
    }

    private func wrap(_ e: Error, _ secrets: [String]) -> BYOSError {
        let cause = (e as? StreamedError)?.cause ?? e
        if let g = cause as? GrokError { return PublicErrors.grok(g) }
        return PublicErrors.from(cause, secrets: secrets, who: name)
    }

    /// Runs `fn` with the stored key, or (Grok) with a subscription access token that is refreshed and retried once
    /// on a 401. Errors come out public, with every token used redacted.
    private func withCredential<T>(_ fn: (String) async throws -> T) async throws -> T {
        let rec = try await read()
        if let rec, rec.kind == "key" {
            do { return try await fn(rec.key) } catch { throw wrap(error, [rec.key]) }
        }
        guard let grok else { throw BYOSError(code: "reconnect-required", message: "Set up \(name) first.") }
        var seen: [String] = []
        do {
            return try await grok.run { token in
                seen.append(token)
                return try await fn(token)
            }
        } catch { throw wrap(error, seen) }
    }

    func status() async throws -> (ready: Bool, account: String?) {
        if let rec = try await read(), rec.kind == "key" { return (true, "API key") }
        guard let grok else { return (false, nil) }
        do {
            let s = try await grok.status()
            return (s.connected, s.connected ? (s.label ?? "\(name) account") : nil)
        } catch let e as GrokError { throw PublicErrors.grok(e) }
    }

    func listModels() async throws -> [BYOSModel] {
        try await withCredential { try await provider.listModels($0) }
    }

    func signIn(apiKey: String?, paste: Bool, emit: @escaping @Sendable (String, String?) -> Void) async throws -> Bool {
        if let grok, (apiKey ?? "").isEmpty {
            do { _ = try await grok.signIn { url, code in emit(url, code) } } catch let e as GrokError { throw PublicErrors.grok(e) }
            try? await store.delete(vaultKey)   // the subscription replaces any pasted key
            return false
        }
        let key = JS.trim(apiKey ?? "")
        if key.isEmpty || key.utf16.count > 512 || JS.hasWhitespace(key) { throw BYOSError.badRequest("Paste a valid API key.") }
        // A cheap authenticated call proves the key works before it is stored.
        let models: [BYOSModel]
        do { models = try await provider.listModels(key) } catch {
            let err = wrap(error, [key])
            if err.code == "canceled" { throw err }
            throw BYOSError(code: "auth-failed", message: JS.prefixUTF16("\(name) did not accept that key. \(err.message)", 240))
        }
        if models.isEmpty { throw BYOSError(code: "auth-failed", message: "\(name) accepted the key but offers no chat models.") }
        do { try await store.set(vaultKey, String(decoding: try JSONEncoder().encode(KeyRecord(kind: "key", key: key)), as: UTF8.self)) } catch {
            throw BYOSError(code: "storage-unavailable", message: "Credentials could not be saved in the Keychain.")
        }
        if let grok { try? await grok.disconnect() }   // a stale sign-in is harmless beside a key
        return false
    }

    func signOut() async throws {
        try? await store.delete(vaultKey)
        if let grok {
            do { try await grok.disconnect() } catch let e as GrokError { throw PublicErrors.grok(e) }
        }
    }

    func complete(model: String, system: String, prompt: String, maxTokens: Int?, onDelta: @escaping @Sendable (String) -> Void,
                  onThinking: @escaping @Sendable () -> Void) async throws -> (text: String, streamed: Bool) {
        let sys = system.isEmpty ? lengthHint("", maxTokens) : (meta.id == "claudeAPI" ? system : lengthHint(system, maxTokens))
        var messages: [ChatMessage] = []
        if !sys.isEmpty { messages.append(ChatMessage(role: "system", content: sys)) }
        messages.append(ChatMessage(role: "user", content: prompt))
        let text = Locked("")
        try await withCredential { key in
            text.withLock { $0 = "" }
            let started = Locked(false)
            do {
                try await provider.stream(key, model: model, messages: messages) { event in
                    switch event {
                    case .text(let t):
                        started.withLock { $0 = true }
                        text.withLock { $0 += t }
                        onDelta(t)
                    case .reasoning: onThinking()   // the model is working; the app counts it as activity
                    case .usage: break
                    }
                }
            } catch {
                // A 401 is retried only before the first delta.
                throw started.current ? StreamedError(cause: error) : error
            }
        }
        return (text.current, true)
    }
}
