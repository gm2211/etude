import Foundation

/// The app-facing BYOS layer (what the Mac app's Node sidecar does, in-process): provider metadata, sign-in,
/// status with a live model list, and streaming completions. Keys and tokens live only in the secret store; nothing
/// this returns or throws contains one.
public actor BYOSHub {
    static let modelTTL: Double = 60
    static let chunk = 48

    private let configuration: BYOSConfiguration
    private let adapters: [any ProviderAdapter]
    private var models: [String: (at: Date, list: [BYOSModel])] = [:]
    private var activeSignIn: (token: UUID, task: Task<Bool, Error>)?

    public init(configuration: BYOSConfiguration = BYOSConfiguration()) {
        self.configuration = configuration
        let http = HTTP(session: configuration.urlSession)
        let store = configuration.secretStore
        let nowMs = configuration.nowMs
        let chatgpt = ChatGPTClient(appName: configuration.appTitle, store: store, http: http, nowMs: nowMs, signInTimeout: configuration.signInTimeout)
        let claude = ClaudeClient(appName: configuration.appTitle, store: store, http: http, nowMs: nowMs,
                                  loopbackPort: configuration.claudeLoopbackPort, signInTimeout: configuration.signInTimeout)
        let grok = GrokClient(store: store, http: http, nowMs: nowMs, sleep: configuration.sleep)
        adapters = [
            ChatGPTAdapter(client: chatgpt),
            ClaudeAdapter(client: claude),
            KeyedAdapter(id: "claudeAPI", name: "Claude API", authKind: "apiKey",
                         setupText: "Create a key in Claude Console. Max and Team plans include monthly API credits.",
                         setupURL: "https://platform.claude.com/settings/keys", provider: ClaudeAPIProvider(http: http), store: store),
            KeyedAdapter(id: "openrouter", name: "OpenRouter", authKind: "apiKey", setupText: "Create a key at openrouter.ai. One key reaches many models.",
                         setupURL: "https://openrouter.ai/settings/keys",
                         provider: OpenRouterProvider(http: http, appTitle: configuration.appTitle, referer: configuration.referer), store: store),
            KeyedAdapter(id: "grok", name: "Grok", authKind: "both", setupText: "Sign in with SuperGrok, or paste an xAI API key from console.x.ai.",
                         setupURL: "https://console.x.ai", provider: CompatibleProvider(http: http, baseURL: CloudEndpoint.xaiBase), store: store, grok: grok),
            KeyedAdapter(id: "groq", name: "Groq", authKind: "apiKey", setupText: "Create a key at console.groq.com.",
                         setupURL: "https://console.groq.com/keys", provider: CompatibleProvider(http: http, baseURL: CloudEndpoint.groqBase), store: store),
            KeyedAdapter(id: "huggingface", name: "Hugging Face", authKind: "apiKey",
                         setupText: "Create a fine-grained access token with Inference Providers permission.",
                         setupURL: "https://huggingface.co/settings/tokens",
                         provider: CompatibleProvider(http: http, baseURL: CloudEndpoint.huggingFaceBase, keyCheckURL: CompatibleProvider.huggingFaceWhoAmI),
                         store: store),
        ]
    }

    init(configuration: BYOSConfiguration, adapters: [any ProviderAdapter]) {
        self.configuration = configuration
        self.adapters = adapters
    }

    // MARK: API

    /// chatgpt, claude, claudeAPI, openrouter, grok, groq, huggingface, in that order.
    public func providers() -> [BYOSProviderInfo] { adapters.map(\.meta) }

    public func status(provider: String) async throws -> BYOSStatus {
        do { return try await statusOf(try adapter(provider)) } catch { throw PublicErrors.publicize(error) }
    }

    /// OAuth providers report the authorize URL (and Grok's device user code) through `onURL` and return when the
    /// sign-in finishes, or right away with `awaitingCode` when Claude's paste-code fallback is waiting (asked for
    /// with `paste`, or because the loopback port is taken). Key providers pass `apiKey`: it is checked against the
    /// provider before it is stored. A new sign-in cancels one still in progress; cancelling the calling task cancels
    /// this one (`canceled`).
    public func signIn(provider: String, apiKey: String? = nil, paste: Bool = false,
                       onURL: @escaping @Sendable (URL, String?) -> Void = { _, _ in }) async throws -> BYOSStatus {
        do {
            let a = try adapter(provider)
            if let apiKey, apiKey.utf16.count > 1024 { throw BYOSError.badRequest("apiKey must be a string up to 1024 characters") }
            // A new sign-in supersedes one still waiting (e.g. switching from the browser flow to the paste-code flow).
            if let previous = activeSignIn {
                previous.task.cancel()
                _ = await previous.task.result
            }
            let token = UUID()
            let emit: @Sendable (String, String?) -> Void = { url, code in if let u = URL(string: url) { onURL(u, code) } }
            let task = Task<Bool, Error> { try await a.signIn(apiKey: apiKey, paste: paste, emit: emit) }
            activeSignIn = (token, task)
            let awaiting: Bool
            do {
                awaiting = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            } catch {
                if activeSignIn?.token == token { activeSignIn = nil }
                if task.isCancelled || Task.isCancelled { throw BYOSError.canceled }
                throw error
            }
            if activeSignIn?.token == token { activeSignIn = nil }
            models[a.meta.id] = nil
            var s = try await statusOf(a)
            s.awaitingCode = awaiting
            return s
        } catch { throw PublicErrors.publicize(error) }
    }

    /// Finishes Claude's paste-code sign-in (the `CODE#STATE` string the console page shows).
    public func submitCode(provider: String, code: String) async throws -> BYOSStatus {
        do {
            let a = try adapter(provider)
            guard a.acceptsCode else { throw BYOSError.badRequest("this provider has no paste-code sign-in") }
            if code.utf16.count > 4096 { throw BYOSError.badRequest("code must be a string up to 4096 characters") }
            try await a.submitCode(code)
            models[a.meta.id] = nil
            return try await statusOf(a)
        } catch { throw PublicErrors.publicize(error) }
    }

    public func signOut(provider: String) async throws {
        do {
            let a = try adapter(provider)
            try await a.signOut()
            models[a.meta.id] = nil
        } catch { throw PublicErrors.publicize(error) }
    }

    /// Streams the answer as text chunks; reasoning and progress call `onThinking` (at most once a second).
    /// `model` nil uses the provider's first model. Cancelling the consumer cancels the HTTP request.
    public nonisolated func complete(provider: String, model: String? = nil, system: String, prompt: String, maxTokens: Int? = nil,
                                     onThinking: (@Sendable () -> Void)? = nil) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.run(provider: provider, model: model, system: system, prompt: prompt, maxTokens: maxTokens,
                                       onThinking: onThinking) { continuation.yield($0) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: PublicErrors.publicize(Task.isCancelled ? CancellationError() : error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Round-trips a throwaway item through the secret store.
    public func keychainWorks() async -> Bool {
        let key = "byos.probe", secret = "probe-\(Crypto.uuid())"
        do {
            try await configuration.secretStore.set(key, secret)
            let back = try await configuration.secretStore.get(key)
            try await configuration.secretStore.delete(key)
            return back == secret
        } catch { return false }
    }

    // MARK: Internals

    private func adapter(_ id: String) throws -> any ProviderAdapter {
        guard id.utf16.count <= 40, let a = adapters.first(where: { $0.meta.id == id }) else {
            throw BYOSError.badRequest("unknown provider: \(JS.prefixUTF16(id, 40))")
        }
        return a
    }

    private func listModels(_ a: any ProviderAdapter) async throws -> [BYOSModel] {
        if let hit = models[a.meta.id], configuration.now().timeIntervalSince(hit.at) < Self.modelTTL, !hit.list.isEmpty { return hit.list }
        let list = try await a.listModels()
        models[a.meta.id] = (configuration.now(), list)
        return list
    }

    private func statusOf(_ a: any ProviderAdapter) async throws -> BYOSStatus {
        let s = try await a.status()
        var list: [BYOSModel] = [], listError: String?, ready = s.ready
        if s.ready {
            do { list = try await listModels(a) } catch {
                let code = PublicErrors.publicize(error).code
                listError = code
                // A credential the provider rejects is not usable; other failures leave the account ready.
                if code == "reconnect-required" { ready = false }
            }
        }
        return BYOSStatus(ready: ready, account: s.account, models: list, error: listError)
    }

    private func run(provider: String, model: String?, system: String, prompt: String, maxTokens: Int?,
                     onThinking: (@Sendable () -> Void)?, yield: @escaping @Sendable (String) -> Void) async throws {
        let a = try adapter(provider)
        if system.utf16.count > 100_000 { throw BYOSError.badRequest("system must be a string up to 100000 characters") }
        if prompt.utf16.count > 200_000 { throw BYOSError.badRequest("prompt must be a string up to 200000 characters") }
        if JS.trim(prompt).isEmpty { throw BYOSError.badRequest("prompt is empty") }
        let chosen: String
        if let model {
            if model.utf16.count > 200 { throw BYOSError.badRequest("model must be a string up to 200 characters") }
            chosen = model
        } else {
            let list = try await listModels(a)
            guard let first = list.first else { throw BYOSError(code: "unavailable", message: "No models are available.") }
            chosen = first.id
        }
        let max = maxTokens.flatMap { $0 > 0 ? $0 : nil }
        // Reasoning models think silently before their first word; a throttled heartbeat says the request is alive.
        let now = configuration.now
        let lastBeat = Locked<Date?>(nil)
        let beat: @Sendable () -> Void = {
            guard let onThinking else { return }
            let t = now()
            let fire = lastBeat.withLock { last -> Bool in
                if let l = last, t.timeIntervalSince(l) < 1 { return false }
                last = t
                return true
            }
            if fire { onThinking() }
        }
        let (text, streamed) = try await a.complete(model: chosen, system: system, prompt: prompt, maxTokens: max, onDelta: yield, onThinking: beat)
        // Providers that only return a finished answer are replayed in chunks.
        if !streamed {
            var rest = Substring(text)
            while !rest.isEmpty {
                if Task.isCancelled { throw CancellationError() }
                yield(String(rest.prefix(Self.chunk)))
                rest = rest.dropFirst(Self.chunk)
            }
        }
    }
}
