import Foundation

struct ChatMessage: Sendable, Equatable {
    let role: String
    let content: String
}

enum ChatEvent: Sendable, Equatable {
    case text(String)
    case reasoning(String)
    case usage(input: Double?, output: Double?, cost: Double?)
}

/// A provider reached with a pasted key (or, for Grok, a subscription access token).
protocol KeyProvider: Sendable {
    func listModels(_ key: String) async throws -> [BYOSModel]
    func stream(_ key: String, model: String, messages: [ChatMessage], onEvent: @Sendable (ChatEvent) -> Void) async throws
    /// Proves a pasted key works before it is stored, and returns the models it reaches.
    func validate(_ key: String) async throws -> [BYOSModel]
}

extension KeyProvider {
    func validate(_ key: String) async throws -> [BYOSModel] { try await listModels(key) }
}

/// Checks a key against an endpoint that requires one. Some model lists (OpenRouter, Hugging Face's router) are
/// public and answer 200 for any key, so they cannot tell a bad key from a good one.
func checkKey(_ http: HTTP, _ url: String, _ key: String, rejected: String, failed: String, openRouterAuth: Bool = false) async throws {
    let r = try await http.send(HTTP.request(url, headers: ["Authorization": "Bearer \(key)"]))
    if r.status == 401 || r.status == 403 { throw ProviderRequestError(message: rejected, status: r.status, openRouterAuth: openRouterAuth) }
    guard r.ok else { throw ProviderRequestError(message: ProviderErrors.safeText(r.json, credential: key) ?? failed, status: r.status) }
}

/// The failure kinds byos classifyProviderError sorts errors into.
enum ProviderErrorKind { case auth, quota, aborted, unavailable }

enum ProviderErrors {
    static func classify(_ error: Error) -> ProviderErrorKind {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return .aborted }
        let status = (error as? ProviderRequestError)?.status ?? (error as? GrokError)?.status
        switch status {
        case 401, 403: return .auth
        case 402, 429: return .quota
        default: return .unavailable
        }
    }

    /// An error body's message: xAI puts a bare string in `error`, others an object with `message`.
    static func text(_ payload: Any?) -> String? {
        guard let p = JS.record(payload) else { return nil }
        if let s = p["error"] as? String, !JS.trim(s).isEmpty { return JS.trim(s) }
        if let m = JS.record(p["error"])?["message"] as? String, !JS.trim(m).isEmpty { return JS.trim(m) }
        return nil
    }

    static func redact(_ text: String, _ secrets: [String]) -> String {
        secrets.filter { !$0.isEmpty }.reduce(text) { $0.components(separatedBy: $1).joined(separator: "[redacted]") }
    }

    static func safeText(_ payload: Any?, credential: String) -> String? { text(payload).map { redact($0, [credential]) } }
}

/// Where each OpenAI-compatible provider lives (byos endpoints.ts).
struct CloudEndpoint: Sendable {
    let baseURL: String
    let apiKey: String
    var headers: [String: String] = [:]

    static let openRouterBase = "https://openrouter.ai/api/v1"
    static let xaiBase = "https://api.x.ai/v1"
    static let groqBase = "https://api.groq.com/openai/v1"
    static let huggingFaceBase = "https://router.huggingface.co/v1"
}

enum OpenAICompatible {
    /// Streams `POST {base}/chat/completions` as chat events.
    static func stream(_ http: HTTP, _ endpoint: CloudEndpoint, model: String, messages: [ChatMessage],
                       onEvent: @Sendable (ChatEvent) -> Void) async throws {
        let body: [String: Any] = ["model": model, "messages": messages.map { ["role": $0.role, "content": $0.content] },
                                   "stream": true, "stream_options": ["include_usage": true]]
        var headers = ["Authorization": "Bearer \(endpoint.apiKey)", "Content-Type": "application/json"]
        headers.merge(endpoint.headers) { $1 }
        let stream = try await http.open(HTTP.request("\(endpoint.baseURL)/chat/completions", method: "POST", headers: headers,
                                                      body: JS.data(body), timeout: 600))
        guard stream.ok else {
            let data = (try? await stream.readAll()) ?? Data()
            throw ProviderRequestError(message: ProviderErrors.safeText(JS.parse(data), credential: endpoint.apiKey)
                                       ?? "The provider answered \(stream.status).", status: stream.status)
        }
        defer { stream.bytes.task.cancel() }
        try await SSE.forEachLine(stream.bytes) { line in
            guard case .data(let data) = SSE.parseLine(line), let chunk = JS.record(JS.parse(Data(data.utf8))) else { return false }
            if let error = ProviderErrors.safeText(chunk, credential: endpoint.apiKey) { throw ProviderRequestError(message: error, status: 200) }
            let delta = JS.record(JS.record((chunk["choices"] as? [Any])?.first)?["delta"])
            let reasoning = JS.present(delta?["reasoning"]) ?? JS.present(delta?["reasoning_content"])
            if let r = reasoning as? String, !r.isEmpty { onEvent(.reasoning(r)) }
            if let c = delta?["content"] as? String, !c.isEmpty { onEvent(.text(c)) }
            if let usage = JS.record(chunk["usage"]) {
                let count = { (x: Any?) in JS.finite(x).flatMap { $0 >= 0 ? $0 : nil } }
                onEvent(.usage(input: count(usage["prompt_tokens"]), output: count(usage["completion_tokens"]), cost: count(usage["cost"])))
            }
            return false
        }
    }

    /// `GET {base}/models`: repeats and non-chat models dropped, newest first.
    static func listModels(_ http: HTTP, _ endpoint: CloudEndpoint) async throws -> [BYOSModel] {
        var headers = ["Authorization": "Bearer \(endpoint.apiKey)"]
        headers.merge(endpoint.headers) { $1 }
        let r = try await http.send(HTTP.request("\(endpoint.baseURL)/models", headers: headers))
        let payload = r.json
        guard r.ok else {
            throw ProviderRequestError(message: ProviderErrors.safeText(payload, credential: endpoint.apiKey) ?? "Could not load models.", status: r.status)
        }
        var seen = Set<String>()
        var rows: [(id: String, name: String?, created: Any?)] = []
        for case let m as [String: Any] in (JS.record(payload)?["data"] as? [Any] ?? []) {
            guard let id = m["id"] as? String, !id.isEmpty, Catalog.isChatModel(id), !seen.contains(id) else { continue }
            seen.insert(id)
            rows.append((id, m["name"] as? String, m["created"]))
        }
        return Catalog.newestFirst(rows.map { (id: $0.id, created: $0.created) }).map { i in
            let row = rows[i]
            return BYOSModel(id: row.id, name: (row.name?.isEmpty == false ? row.name! : row.id))
        }
    }
}

enum Catalog {
    /// Id words that mark image, video, audio, embedding or moderation models.
    static let nonChatWords: Set<String> = ["imagine", "image", "video", "embed", "embedding", "tts", "whisper", "dall", "moderation",
                                            "transcribe", "sora", "realtime", "audio", "speech", "imagen", "banana", "veo", "lyria"]

    static func isChatModel(_ id: String) -> Bool {
        !id.lowercased().split(whereSeparator: { !($0.isASCII && ($0.isLetter || $0.isNumber)) }).contains { nonChatWords.contains(String($0)) }
    }

    private static func isDigits(_ s: Substring) -> Bool { !s.isEmpty && s.allSatisfy(\.isASCIIDigitChar) }

    /// A dated build (a 4-8 digit segment) or a plain-word qualifier after the version.
    static func isVariantId(_ id: String) -> Bool {
        let dashParts = id.split(separator: "-", omittingEmptySubsequences: false)
        if dashParts.contains(where: { isDigits($0) && (4...8).contains($0.count) }) { return true }
        let parts = id.lowercased().split(separator: "-", omittingEmptySubsequences: false)
        guard let first = parts.firstIndex(where: { $0.contains(where: \.isASCIIDigitChar) }) else { return false }
        return parts[(first + 1)...].contains { !$0.isEmpty && $0.allSatisfy { ("a"..."z").contains($0) } }
    }

    /// Numeric version segments, ignoring date segments: `grok-4.20-0309-reasoning` is [4, 20].
    static func versionOf(_ id: String) -> [Int] {
        id.split(separator: "-", omittingEmptySubsequences: false).filter { !(isDigits($0) && (4...8).contains($0.count)) }.flatMap { part in
            part.split(whereSeparator: { !$0.isASCIIDigitChar }).compactMap { Int($0) }
        }
    }

    static func compareVersionsDescending(_ a: [Int], _ b: [Int]) -> Int {
        for i in 0..<max(a.count, b.count) {
            let diff = (i < b.count ? b[i] : -1) - (i < a.count ? a[i] : -1)
            if diff != 0 { return diff }
        }
        return 0
    }

    /// Indices of `models` ordered newest first: `created` first, then undated before variants, then higher version.
    static func newestFirst(_ models: [(id: String, created: Any?)]) -> [Int] {
        let keyed = models.enumerated().map { (i, m) in
            (index: i, created: JS.finite(m.created) ?? -.infinity, variant: isVariantId(m.id) ? 1 : 0, version: versionOf(m.id))
        }
        return keyed.sorted { a, b in
            if a.created != b.created { return a.created > b.created }
            if a.variant != b.variant { return a.variant < b.variant }
            let v = compareVersionsDescending(a.version, b.version)
            if v != 0 { return v < 0 }
            return a.index < b.index
        }.map(\.index)
    }

    private static func regex(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p) }
    private static let recommended = regex(#"gpt-5\.[2-9]|claude.*(?:opus|sonnet).*4|gemini.*(?:3|3\.1).*pro|grok-4|sonar-pro|deep-research"#)
    private static let balanced = regex(#"gpt-5|claude.*sonnet|gemini.*flash(?!.*lite)|o3|o4-mini|sonar"#)
    private static let lightweight = regex(#"lite|nano|haiku|flash-lite|\bfree\b"#)

    /// OpenRouter's fit rank: recommended 0, balanced 1, standard 2, lightweight 3.
    static func fitRank(id: String, name: String) -> Int {
        let v = "\(id) \(name)".lowercased()
        let range = NSRange(v.startIndex..., in: v)
        if recommended.firstMatch(in: v, range: range) != nil { return 0 }
        if balanced.firstMatch(in: v, range: range) != nil { return 1 }
        if lightweight.firstMatch(in: v, range: range) != nil { return 3 }
        return 2
    }
}

struct OpenRouterProvider: KeyProvider {
    let http: HTTP
    let appTitle: String
    let referer: String

    func listModels(_ key: String) async throws -> [BYOSModel] {
        let r = try await http.send(HTTP.request("\(CloudEndpoint.openRouterBase)/models", headers: ["Authorization": "Bearer \(key)"]))
        if r.status == 401 || r.status == 403 {
            throw ProviderRequestError(message: "OpenRouter rejected this key. Reconnect your OpenRouter account.", status: r.status, openRouterAuth: true)
        }
        let payload = r.json
        guard r.ok else {
            throw ProviderRequestError(message: ProviderErrors.safeText(payload, credential: key) ?? "Could not load OpenRouter models.", status: r.status)
        }
        var rows: [(id: String, name: String, rank: Int)] = []
        for case let m as [String: Any] in (JS.record(payload)?["data"] as? [Any] ?? []) {
            guard let id = m["id"] as? String, !id.isEmpty, (m["supported_parameters"] as? [Any])?.contains(where: { $0 as? String == "tools" }) == true
            else { continue }
            let name = (m["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
            rows.append((id, name, Catalog.fitRank(id: id, name: name)))
        }
        let sorted = rows.enumerated().sorted { a, b in
            if a.element.rank != b.element.rank { return a.element.rank < b.element.rank }
            let c = a.element.name.compare(b.element.name, options: [], range: nil, locale: Locale(identifier: "en"))
            if c != .orderedSame { return c == .orderedAscending }
            return a.offset < b.offset
        }
        return sorted.map { BYOSModel(id: $0.element.id, name: $0.element.name) }
    }

    func validate(_ key: String) async throws -> [BYOSModel] {
        try await checkKey(http, "\(CloudEndpoint.openRouterBase)/key", key, rejected: "OpenRouter rejected this key. Reconnect your OpenRouter account.",
                           failed: "Could not check the OpenRouter key.", openRouterAuth: true)
        return try await listModels(key)
    }

    func stream(_ key: String, model: String, messages: [ChatMessage], onEvent: @Sendable (ChatEvent) -> Void) async throws {
        let endpoint = CloudEndpoint(baseURL: CloudEndpoint.openRouterBase, apiKey: key, headers: ["HTTP-Referer": referer, "X-OpenRouter-Title": appTitle])
        try await OpenAICompatible.stream(http, endpoint, model: model, messages: messages, onEvent: onEvent)
    }
}

/// Groq, Hugging Face and Grok (xAI): plain OpenAI-compatible endpoints.
struct CompatibleProvider: KeyProvider {
    static let huggingFaceWhoAmI = "https://huggingface.co/api/whoami-v2"
    let http: HTTP
    let baseURL: String
    /// An endpoint that needs a valid key, for providers whose model list is public.
    var keyCheckURL: String?

    func listModels(_ key: String) async throws -> [BYOSModel] {
        try await OpenAICompatible.listModels(http, CloudEndpoint(baseURL: baseURL, apiKey: key))
    }

    func validate(_ key: String) async throws -> [BYOSModel] {
        if let keyCheckURL {
            try await checkKey(http, keyCheckURL, key, rejected: "The provider rejected this token.", failed: "Could not check the token.")
        }
        return try await listModels(key)
    }

    func stream(_ key: String, model: String, messages: [ChatMessage], onEvent: @Sendable (ChatEvent) -> Void) async throws {
        try await OpenAICompatible.stream(http, CloudEndpoint(baseURL: baseURL, apiKey: key), model: model, messages: messages, onEvent: onEvent)
    }
}

/// Anthropic's API with a pasted key (byos claude.ts): `x-api-key` for an `sk-ant-api…` key, otherwise a Bearer
/// subscription token with the OAuth beta flags and the Claude Code system block.
struct ClaudeAPIProvider: KeyProvider {
    static let api = "https://api.anthropic.com/v1"
    let http: HTTP

    /// Anything that is not an `sk-ant-api…` key is a subscription (OAuth) credential.
    static func isSubscription(_ raw: String) -> Bool {
        let t = JS.trim(raw)
        return !t.isEmpty && !(t.hasPrefix("sk-ant-") && !t.hasPrefix("sk-ant-oat"))
    }

    static func headers(_ key: String, json: Bool) -> [String: String] {
        var h: [String: String] = isSubscription(key)
            ? ["Authorization": "Bearer \(JS.trim(key))", "anthropic-beta": ClaudeOAuth.beta]
            : ["x-api-key": key]
        h["anthropic-version"] = "2023-06-01"
        h["anthropic-dangerous-direct-browser-access"] = "true"
        if json { h["content-type"] = "application/json" }
        return h
    }

    func listModels(_ key: String) async throws -> [BYOSModel] {
        var models: [BYOSModel] = []
        var after = ""
        for _ in 0..<5 {
            var url = "\(Self.api)/models?limit=100"
            if !after.isEmpty { url += "&after_id=\(Form.encodeComponent(after).replacingOccurrences(of: "+", with: "%20"))" }
            let r = try await http.send(HTTP.request(url, headers: Self.headers(key, json: false)))
            let payload = JS.record(r.json) ?? [:]
            guard r.ok else {
                throw ProviderRequestError(message: ProviderErrors.safeText(payload, credential: key) ?? "Claude model list failed (\(r.status)).", status: r.status)
            }
            for case let m as [String: Any] in (payload["data"] as? [Any] ?? []) {
                guard let id = m["id"] as? String, !JS.trim(id).isEmpty, !JS.hasWhitespace(id) else { continue }
                let name = (m["display_name"] as? String).flatMap { JS.trim($0).isEmpty ? nil : $0 } ?? id
                models.append(BYOSModel(id: id, name: name))
            }
            guard JS.bool(payload["has_more"]) == true, let last = payload["last_id"] as? String else { break }
            after = last
        }
        return models
    }

    func stream(_ key: String, model: String, messages: [ChatMessage], onEvent: @Sendable (ChatEvent) -> Void) async throws {
        let userSystem = messages.filter { $0.role == "system" }.map(\.content).joined(separator: "\n\n")
        var body: [String: Any] = ["model": model, "max_tokens": 16_000, "stream": true,
                                   "messages": messages.filter { $0.role != "system" }.map { ["role": $0.role, "content": $0.content] }]
        if Self.isSubscription(key) {
            var system = [["type": "text", "text": ClaudeOAuth.systemPrefix]]
            if !userSystem.isEmpty { system.append(["type": "text", "text": userSystem]) }
            body["system"] = system
        } else if !userSystem.isEmpty {
            body["system"] = userSystem
        }
        let stream = try await http.open(HTTP.request("\(Self.api)/messages", method: "POST", headers: Self.headers(key, json: true),
                                                      body: JS.data(body), timeout: 600))
        guard stream.ok else {
            let data = (try? await stream.readAll()) ?? Data()
            throw ProviderRequestError(message: ProviderErrors.safeText(JS.parse(data), credential: key) ?? "Claude answered \(stream.status).",
                                       status: stream.status)
        }
        defer { stream.bytes.task.cancel() }
        var inputTokens: Double?
        try await SSE.forEachLine(stream.bytes) { line in
            guard case .data(let raw) = SSE.parseLine(line), let data = JS.record(JS.parse(Data(raw.utf8))) else { return false }
            let type = data["type"] as? String
            if type == "error" { throw ProviderRequestError(message: ProviderErrors.safeText(data, credential: key) ?? "Claude stopped with an error.", status: 200) }
            if type == "message_start", let n = JS.number(JS.record(JS.record(data["message"])?["usage"])?["input_tokens"]) { inputTokens = n }
            if type == "content_block_delta", let d = JS.record(data["delta"]) {
                if d["type"] as? String == "text_delta", let t = d["text"] as? String { onEvent(.text(t)) }
                if d["type"] as? String == "thinking_delta", let t = d["thinking"] as? String { onEvent(.reasoning(t)) }
            }
            if type == "message_delta", let out = JS.number(JS.record(data["usage"])?["output_tokens"]) {
                onEvent(.usage(input: inputTokens, output: out, cost: nil))
            }
            return false
        }
    }
}
