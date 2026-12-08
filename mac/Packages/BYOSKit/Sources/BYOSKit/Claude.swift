import Foundation

struct ClaudeError: SafeError, Equatable {
    let code: String
    let status: Int?
    init(_ code: String, _ status: Int?) {
        self.code = code
        self.status = status
    }
    init(_ code: String) { self.init(code, nil) }

    static let messages: [String: String] = [
        "storage-unavailable": "Claude credentials could not be read or saved in protected storage.",
        "auth-failed": "Claude sign-in could not be verified. Try again.",
        "reconnect-required": "Sign in with Claude again.",
        "quota": "Claude usage is limited. Review your usage in Claude settings.",
        "unavailable": "Claude is temporarily unavailable. Try again later.",
        "unsupported": "This Claude request or account is not supported.",
        "invalid-response": "Claude did not return a complete, valid answer.",
        "canceled": "Claude request canceled.",
        "busy": "Another Claude operation is active. Try again after it finishes.",
        "port-in-use": "The local sign-in port is busy. Use the paste-code sign-in instead.",
    ]
    var message: String { Self.messages[code] ?? Self.messages["unavailable"]! }

    static func http(_ status: Int) -> ClaudeError {
        ClaudeError(status == 401 ? "reconnect-required" : status == 429 || status == 529 ? "quota"
            : status == 403 || status == 400 || status == 404 ? "unsupported" : "unavailable", status)
    }
}

/// Claude Pro/Max subscription OAuth: the public Claude Code client's endpoints and request shapes (byos-core claude-oauth).
enum ClaudeOAuth {
    static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    static let authorizeURL = "https://claude.com/cai/oauth/authorize"
    static let tokenURL = "https://platform.claude.com/v1/oauth/token"
    static let scope = "user:profile user:inference"
    /// Console page that shows a `CODE#STATE` string for the user to copy back.
    static let pasteRedirectURI = "https://platform.claude.com/oauth/code/callback"
    /// Beta flags a subscription Bearer token needs.
    static let beta = "oauth-2025-04-20,claude-code-20250219"
    /// Subscription tokens are only honored for requests that open with this system block.
    static let systemPrefix = "You are Claude Code, Anthropic's official CLI for Claude."
    static let loopbackPath = "/callback"

    struct PKCE: Sendable, Equatable {
        let verifier: String, challenge: String, state: String, redirectUri: String

        static func make(redirectUri: String) -> PKCE {
            let verifier = Crypto.randomBase64URL(32)
            return PKCE(verifier: verifier, challenge: Crypto.s256(verifier), state: Crypto.randomBase64URL(32), redirectUri: redirectUri)
        }
    }

    static func authorizeURL(_ p: PKCE) -> String {
        Form.url(authorizeURL, [("code", "true"), ("client_id", clientID), ("response_type", "code"), ("redirect_uri", p.redirectUri),
                                ("scope", scope), ("code_challenge", p.challenge), ("code_challenge_method", "S256"), ("state", p.state)])
    }

    /// Accepts `CODE#STATE` (as the console page shows it) or a bare code; nil when unusable.
    static func parsePastedCode(_ pasted: String, expectedState: String) -> String? {
        let parts = JS.trim(pasted).components(separatedBy: "#")
        let code = parts[0], state = parts.count > 1 ? parts[1] : expectedState
        guard !code.isEmpty, code.utf16.count <= 4096, !JS.hasWhitespace(code), state == expectedState else { return nil }
        return code
    }

    static func exchangeBody(code: String, pkce: PKCE) -> [String: Any] {
        ["grant_type": "authorization_code", "code": code, "state": pkce.state, "client_id": clientID,
         "redirect_uri": pkce.redirectUri, "code_verifier": pkce.verifier]
    }

    static func refreshBody(_ refreshToken: String) -> [String: Any] {
        ["grant_type": "refresh_token", "refresh_token": refreshToken, "client_id": clientID]
    }
}

struct ClaudeTokens: Codable, Sendable, Equatable {
    var access: String
    var refresh: String?
    var expiresAt: Double
    var label: String?
}

struct ClaudeState: Codable, Sendable, Equatable {
    var version: Int
    var tokens: ClaudeTokens?
}

/// Claude Pro/Max subscription client (byos-claude-local): loopback sign-in on localhost:54134 with a paste-code
/// fallback, Keychain-held rotating tokens, and direct Messages API calls with the subscription headers.
final class ClaudeClient: Sendable {
    static let api = "https://api.anthropic.com/v1"
    static let anthropicVersion = "2023-06-01"
    static let recordKey = "byos.claude"
    static let thinkingFloor = 4096

    let appName: String
    let store: any BYOSSecretStore
    let http: HTTP
    let nowMs: @Sendable () -> Double
    let loopbackPort: UInt16
    let signInTimeout: Double
    private let lock = AsyncLock()
    private let signingIn = Locked(false)
    private let paste = Locked<ClaudeOAuth.PKCE?>(nil)

    init(appName: String, store: any BYOSSecretStore, http: HTTP, nowMs: @escaping @Sendable () -> Double, loopbackPort: UInt16 = 54134,
         signInTimeout: Double = 300) {
        self.appName = appName
        self.store = store
        self.http = http
        self.nowMs = nowMs
        self.loopbackPort = loopbackPort
        self.signInTimeout = signInTimeout
    }

    /// 5-series models think by default and take `output_config.effort`; older ones think only when asked.
    static func thinksByDefault(_ model: String) -> Bool {
        var parts = model.lowercased().components(separatedBy: "-")
        guard !parts.isEmpty, parts.removeFirst() == "claude" else { return false }
        if let first = parts.first, !first.isEmpty, !first.allSatisfy(\.isASCIIDigitChar) { parts.removeFirst() }
        guard let v = parts.first, !v.isEmpty, v.allSatisfy(\.isASCIIDigitChar), let n = Int(v) else { return false }
        return n >= 5
    }

    static func parseState(_ raw: String?) throws -> ClaudeState {
        guard let raw else { return ClaudeState(version: 1) }
        let bad = ClaudeError("storage-unavailable")
        guard let s = try? JSONDecoder().decode(ClaudeState.self, from: Data(raw.utf8)), s.version == 1 else { throw bad }
        if let t = s.tokens {
            guard JS.text(t.access) != nil, t.refresh.map({ JS.text($0) != nil }) ?? true, t.expiresAt.isFinite,
                  t.label.map({ JS.text($0, max: 320) != nil }) ?? true else { throw bad }
        }
        return s
    }

    private func load() async throws -> ClaudeState {
        let raw: String?
        do { raw = try await store.get(Self.recordKey) } catch { throw ClaudeError("storage-unavailable") }
        return try Self.parseState(raw)
    }

    private func save(_ s: ClaudeState) async throws {
        do { try await store.set(Self.recordKey, String(decoding: try JS.encoder().encode(s), as: UTF8.self)) } catch {
            throw ClaudeError("storage-unavailable")
        }
    }

    private func locked<T>(_ body: () async throws -> T) async throws -> T { try await lock.run(body) }

    static func status(_ s: ClaudeState) -> (connected: Bool, label: String?) {
        guard let t = s.tokens else { return (false, nil) }
        return (true, t.label ?? "Claude subscription")
    }

    private func call(_ r: URLRequest) async throws -> HTTPResult {
        try ClaudeError.checkCancel()
        do { return try await http.send(r) } catch {
            try ClaudeError.checkCancel()
            throw ClaudeError("unavailable")
        }
    }

    private func tokens(from v: [String: Any], previous: ClaudeTokens?) throws -> ClaudeTokens {
        guard let access = JS.text(v["access_token"]) else { throw ClaudeError("auth-failed") }
        if v["refresh_token"] != nil, JS.text(v["refresh_token"]) == nil { throw ClaudeError("auth-failed") }
        let expiresIn = JS.number(v["expires_in"]).flatMap { $0 > 0 ? $0 : nil } ?? 8 * 3600
        let email = JS.text(JS.record(v["account"])?["email_address"], max: 256)
        return ClaudeTokens(access: access, refresh: JS.text(v["refresh_token"]) ?? previous?.refresh, expiresAt: nowMs() + expiresIn * 1000,
                            label: email ?? previous?.label)
    }

    private static func body(_ r: HTTPResult) throws -> [String: Any] {
        guard let v = JS.record(r.json) else { throw ClaudeError("invalid-response") }
        return v
    }

    private func tokenRequest(_ body: [String: Any]) -> URLRequest {
        HTTP.request(ClaudeOAuth.tokenURL, method: "POST", headers: ["Content-Type": "application/json"], body: JS.data(body))
    }

    private func exchange(code: String, pkce: ClaudeOAuth.PKCE) async throws -> (connected: Bool, label: String?) {
        let r = try await call(tokenRequest(ClaudeOAuth.exchangeBody(code: code, pkce: pkce)))
        guard r.ok else { throw ClaudeError("auth-failed", r.status) }
        let t = try tokens(from: try Self.body(r), previous: nil)
        return try await locked {
            let s = ClaudeState(version: 1, tokens: t)
            try await save(s)
            return Self.status(s)
        }
    }

    /// The access token to use. With `rejected` (the token the API just refused with 401) it refreshes now unless
    /// another caller already rotated it. A rotated grant is saved even if the caller cancels.
    private func credential(rejected: String? = nil) async throws -> String {
        try await locked {
            var s = try await load()
            guard let t = s.tokens else { throw ClaudeError("reconnect-required") }
            let fresh = t.expiresAt > nowMs() + 60_000
            if rejected == nil ? fresh : (t.access != rejected && fresh) { return t.access }
            guard let refresh = t.refresh else {
                s.tokens = nil
                try await save(s)
                throw ClaudeError("reconnect-required")
            }
            let next = try await Task { () -> String in
                let r = try await self.call(self.tokenRequest(ClaudeOAuth.refreshBody(refresh)))
                if r.status == 400 || r.status == 401 {
                    try await self.save(ClaudeState(version: 1))
                    throw ClaudeError("reconnect-required", r.status)
                }
                guard r.ok else { throw ClaudeError("unavailable", r.status) }
                let n = try self.tokens(from: try Self.body(r), previous: t)
                try await self.save(ClaudeState(version: 1, tokens: n))
                return n.access
            }.value
            try ClaudeError.checkCancel()
            return next
        }
    }

    private func headers(_ access: String, json: Bool) -> [String: String] {
        var h = ["Authorization": "Bearer \(access)", "anthropic-version": Self.anthropicVersion, "anthropic-beta": ClaudeOAuth.beta]
        if json { h["Content-Type"] = "application/json" }
        return h
    }

    // MARK: Public operations

    func status() async throws -> (connected: Bool, label: String?) {
        try await ClaudeError.guarded { try await locked { Self.status(try await load()) } }
    }

    /// Loopback sign-in. Fails with `port-in-use` when the callback port is taken.
    func signIn(openBrowser: @escaping @Sendable (String) -> Void) async throws -> (connected: Bool, label: String?) {
        let free = signingIn.withLock { busy -> Bool in
            if busy { return false }
            busy = true
            return true
        }
        guard free else { throw ClaudeError("busy") }
        defer { signingIn.withLock { $0 = false } }
        return try await ClaudeError.guarded {
            let (code, pkce) = try await loopbackAuthorize(openBrowser: openBrowser)
            return try await exchange(code: code, pkce: pkce)
        }
    }

    private struct Callback: Sendable { let code: String }

    /// Binds 127.0.0.1 (and ::1 when available, since `localhost` can resolve to either) and waits for the redirect.
    private func loopbackAuthorize(openBrowser: @escaping @Sendable (String) -> Void) async throws -> (String, ClaudeOAuth.PKCE) {
        try ClaudeError.checkCancel()
        let callback = OneShot<Callback>()
        let settled = Locked(false)
        let pkceBox = Locked<ClaudeOAuth.PKCE?>(nil)
        let boundPort = Locked<UInt16>(0)
        let fail: @Sendable (String) -> Void = { code in
            if settled.withLock({ s -> Bool in defer { s = true }; return !s }) { callback.resolve(.failure(ClaudeError(code))) }
        }
        let app = appName
        let server = LoopbackServer { req in
            let port = boundPort.current
            let hosts = ["localhost:\(port)", "127.0.0.1:\(port)", "[::1]:\(port)"]
            if settled.current || req.method != "GET" || req.target.utf16.count > 8192 || !hosts.contains(req.host ?? "") {
                return (.text(400, "Invalid callback."), nil)
            }
            guard let url = CallbackURL(target: req.target), let pkce = pkceBox.current else { return (.text(400, "Invalid callback."), nil) }
            // Browsers also ask for /favicon.ico and open speculative connections; only the callback counts.
            if url.path != ClaudeOAuth.loopbackPath { return (.text(404, "Not found."), nil) }
            let code = url.first("code")
            guard !url.has("error"), Crypto.equal(url.first("state"), pkce.state), let code, !code.isEmpty, code.utf16.count <= 4096 else {
                fail("auth-failed")
                return (.text(400, "Sign-in could not be verified."), nil)
            }
            guard settled.withLock({ s -> Bool in defer { s = true }; return !s }) else { return (.text(400, "Invalid callback."), nil) }
            return (.returnPage(provider: "Claude", app: app), { callback.resolve(.success(Callback(code: code))) })
        }
        let timeout = signInTimeout
        let timer = Task { try? await Task.sleep(nanoseconds: UInt64(timeout * 1e9)); if !Task.isCancelled { fail("canceled") } }
        defer {
            timer.cancel()
            server.stop()
        }
        do {
            let port: UInt16
            do { port = try await server.listen(host: "127.0.0.1", port: loopbackPort) } catch {
                try ClaudeError.checkCancel()
                let why = (error as? LoopbackServer.BindFailed).map { $0.inUse ? "address in use" : $0.reason } ?? "\(error)"
                LoopbackServer.log.notice("Claude sign-in falls back to paste-code: port \(self.loopbackPort, privacy: .public) unavailable (\(why, privacy: .public))")
                throw ClaudeError("port-in-use")
            }
            boundPort.withLock { $0 = port }
            _ = try? await server.listen(host: "::1", port: port)
            let pkce = ClaudeOAuth.PKCE.make(redirectUri: "http://localhost:\(port)\(ClaudeOAuth.loopbackPath)")
            pkceBox.withLock { $0 = pkce }
            try ClaudeError.checkCancel()
            openBrowser(ClaudeOAuth.authorizeURL(pkce))
            let result = try await callback.value(onCancel: { ClaudeError("canceled") })
            try ClaudeError.checkCancel()
            return (result.code, pkce)
        } catch {
            try ClaudeError.checkCancel()
            if let e = error as? ClaudeError { throw e }
            throw ClaudeError("auth-failed")
        }
    }

    /// Paste fallback, step 1: the URL to open. The console page then shows a `CODE#STATE` string.
    func beginPasteSignIn() -> String {
        let p = ClaudeOAuth.PKCE.make(redirectUri: ClaudeOAuth.pasteRedirectURI)
        paste.withLock { $0 = p }
        return ClaudeOAuth.authorizeURL(p)
    }

    /// Paste fallback, step 2.
    func completePasteSignIn(_ pasted: String) async throws -> (connected: Bool, label: String?) {
        guard let pkce = paste.current else { throw ClaudeError("auth-failed") }
        return try await ClaudeError.guarded {
            guard let code = ClaudeOAuth.parsePastedCode(pasted, expectedState: pkce.state) else { throw ClaudeError("auth-failed") }
            let status = try await exchange(code: code, pkce: pkce)
            paste.withLock { $0 = nil }
            return status
        }
    }

    func disconnect() async throws {
        try await ClaudeError.guarded { try await locked { try await save(ClaudeState(version: 1)) } }
    }

    /// Sends an authenticated request; a 401 forces one refresh and one retry.
    private func authed(_ send: (String) async throws -> HTTPResult) async throws -> HTTPResult {
        let access = try await credential()
        let r = try await send(access)
        if r.status != 401 { return r }
        return try await send(try await credential(rejected: access))
    }

    func listModels() async throws -> [BYOSModel] {
        try await ClaudeError.guarded {
            var models: [BYOSModel] = []
            var after = ""
            for _ in 0..<5 {
                var url = "\(Self.api)/models?limit=100"
                if !after.isEmpty { url += "&after_id=\(Form.encodeComponent(after).replacingOccurrences(of: "+", with: "%20"))" }
                let r = try await authed { access in try await call(HTTP.request(url, headers: headers(access, json: false))) }
                guard r.ok else { throw ClaudeError.http(r.status) }
                let payload = try Self.body(r)
                guard let data = payload["data"] as? [Any] else { throw ClaudeError("invalid-response") }
                for case let m as [String: Any] in data {
                    if let id = JS.text(m["id"], max: 128), !JS.hasWhitespace(id) { models.append(BYOSModel(id: id, name: JS.text(m["display_name"], max: 256) ?? id)) }
                }
                guard JS.bool(payload["has_more"]) == true, let last = JS.text(payload["last_id"]) else { break }
                after = last
            }
            if models.isEmpty { throw ClaudeError("unsupported") }
            return models
        }
    }

    /// Streams a Messages API answer; `onText` gets each text delta.
    func generate(model: String, input: String, instructions: String?, maxTokens: Int?, onText: (@Sendable (String) -> Void)?) async throws -> String {
        try await ClaudeError.guarded {
            guard JS.text(model, max: 128) != nil, !JS.hasWhitespace(model), !JS.trim(input).isEmpty, input.utf16.count <= 1_000_000,
                  (instructions?.utf16.count ?? 0) <= 1_000_000 else { throw ClaudeError("unsupported") }
            let think = Self.thinksByDefault(model)
            let maxTok = (maxTokens ?? 0) > 0 ? maxTokens! : 2048
            var system: [[String: String]] = [["type": "text", "text": ClaudeOAuth.systemPrefix]]
            if let instructions, !instructions.isEmpty { system.append(["type": "text", "text": instructions]) }
            var payload: [String: Any] = [
                "model": model, "stream": true,
                // Thinking counts against max_tokens; low effort plus a floor leaves room to answer.
                "max_tokens": think ? max(maxTok, Self.thinkingFloor) : maxTok,
                "system": system, "messages": [["role": "user", "content": input]],
            ]
            if think { payload["output_config"] = ["effort": "low"] }
            let body = JS.data(payload)
            func open(_ access: String) async throws -> HTTPStream {
                let req = HTTP.request("\(Self.api)/messages", method: "POST", headers: headers(access, json: true), body: body, timeout: 600)
                do { return try await http.open(req) } catch {
                    try ClaudeError.checkCancel()
                    throw ClaudeError("unavailable")
                }
            }
            let access = try await credential()
            var stream = try await open(access)
            if stream.status == 401 {
                stream.bytes.task.cancel()
                stream = try await open(try await credential(rejected: access))
            }
            guard stream.ok else {
                stream.bytes.task.cancel()
                throw ClaudeError.http(stream.status)
            }
            defer { stream.bytes.task.cancel() }
            var text = "", ended = false
            try await SSE.forEachLine(stream.bytes) { raw in
                let l = JS.trim(raw)
                guard l.hasPrefix("data:"), let data = JS.record(JS.parse(Data(l.dropFirst(5).utf8))) else { return false }
                let type = data["type"] as? String
                if type == "error" { throw ClaudeError("unavailable") }
                if type == "message_stop" { ended = true }
                if type == "content_block_delta", let d = JS.record(data["delta"]), d["type"] as? String == "text_delta", let t = d["text"] as? String {
                    text += t
                    onText?(t)
                }
                return false
            }
            if !ended || JS.trim(text).isEmpty { throw ClaudeError("invalid-response") }
            return text
        }
    }
}

extension Character {
    var isASCIIDigitChar: Bool { ("0"..."9").contains(self) }
}
