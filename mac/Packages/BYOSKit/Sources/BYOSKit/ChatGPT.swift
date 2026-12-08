import Foundation

struct ChatGPTTokens: Codable, Sendable, Equatable {
    var access: String
    var refresh: String?
    var id: String?
    var expiresAt: Double
    var scopes: [String]
    var earliestRefreshAt: Double?
}

struct ChatGPTRegistration: Codable, Sendable, Equatable {
    var id: String
    var label: String
    var clientId: String
    var subject: String?
    var tokens: ChatGPTTokens?
}

/// The one secret record: host identity, every app registration (account) and the active one.
struct ChatGPTState: Codable, Sendable, Equatable {
    var version: Int
    var revision: Int
    var hostId: String
    var active: String?
    var registrations: [ChatGPTRegistration]
}

struct ChatGPTAccount: Sendable, Equatable {
    let id: String
    let label: String
    let connected: Bool
}

struct ChatGPTStatus: Sendable, Equatable {
    var connected: Bool
    var planEnabled: Bool
    var account: ChatGPTAccount?
}

/// Sign in with ChatGPT for a native app (byos-chatgpt-local): an app-specific registration per account through the
/// loopback authorization flow, a verified id_token, rotating refresh grants committed before use, the live model
/// list and completed-only Responses answers.
final class ChatGPTClient: Sendable {
    static let issuer = "https://auth.openai.com"
    static let authorizeURL = "\(issuer)/api/accounts/authorize"
    static let tokenURL = "\(issuer)/api/accounts/oauth/token"
    static let resource = "https://api.openai.com/v1"
    static let scopes = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
    static let recordKey = "byos.chatgpt"
    static let terminalRefresh: Set<String> = ["invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
                                               "refresh_token_invalidated", "refresh_token_reused"]

    let appName: String
    let store: any BYOSSecretStore
    let http: HTTP
    let nowMs: @Sendable () -> Double
    let signInTimeout: Double
    private let lock = AsyncLock()
    private let ops = OpRegistry()
    private let signingIn = Locked(false)

    init(appName: String, store: any BYOSSecretStore, http: HTTP, nowMs: @escaping @Sendable () -> Double, signInTimeout: Double = 300) {
        self.appName = appName
        self.store = store
        self.http = http
        self.nowMs = nowMs
        self.signInTimeout = signInTimeout
    }

    // MARK: State

    static func planEnabled(_ t: ChatGPTTokens?) -> Bool {
        guard let t else { return false }
        return t.scopes.contains("chatgpt.tokens.use.direct") && t.scopes.contains("resource.invoke")
    }

    static func account(_ r: ChatGPTRegistration) -> ChatGPTAccount { ChatGPTAccount(id: r.id, label: r.label, connected: r.tokens != nil) }

    static func status(_ s: ChatGPTState) -> ChatGPTStatus {
        let r = s.registrations.first { $0.id == s.active }
        return ChatGPTStatus(connected: r?.tokens != nil, planEnabled: planEnabled(r?.tokens), account: r.map(account))
    }

    static func parseState(_ raw: String?) throws -> ChatGPTState {
        guard let raw else { return ChatGPTState(version: 1, revision: 0, hostId: "urn:uuid:\(Crypto.uuid())", active: nil, registrations: []) }
        let bad = ChatGPTError("storage-unavailable")
        guard raw.utf16.count <= 1024 * 1024, let s = try? JSONDecoder().decode(ChatGPTState.self, from: Data(raw.utf8)) else { throw bad }
        guard s.version == 1, s.revision >= 0, JS.text(s.hostId, max: 512) != nil, s.registrations.count <= 100 else { throw bad }
        if let a = s.active, JS.text(a, max: 128) == nil { throw bad }
        var ids = Set<String>(), clients = Set<String>()
        for r in s.registrations {
            guard JS.text(r.id, max: 128) != nil, JS.text(r.label, max: 320) != nil, JS.text(r.clientId, max: 512) != nil,
                  !ids.contains(r.id), !clients.contains(r.clientId) else { throw bad }
            if let sub = r.subject, JS.text(sub, max: 512) == nil { throw bad }
            ids.insert(r.id)
            clients.insert(r.clientId)
            if let t = r.tokens {
                guard r.subject != nil, JS.text(t.access) != nil, t.refresh.map({ JS.text($0) != nil }) ?? true,
                      t.id.map({ JS.text($0) != nil }) ?? true, t.expiresAt.isFinite,
                      t.scopes.allSatisfy({ JS.text($0, max: 128) != nil }) else { throw bad }
            }
        }
        if let a = s.active, !ids.contains(a) { throw bad }
        return s
    }

    private func load() async throws -> ChatGPTState {
        let raw: String?
        do { raw = try await store.get(Self.recordKey) } catch { throw ChatGPTError("storage-unavailable") }
        return try Self.parseState(raw)
    }

    private func save(_ s: ChatGPTState) async throws {
        do {
            let data = try JSONEncoder().encode(s)
            try await store.set(Self.recordKey, String(decoding: data, as: UTF8.self))
        } catch { throw ChatGPTError("storage-unavailable") }
    }

    private func locked<T>(_ body: () async throws -> T) async throws -> T { try await lock.run(body) }

    // MARK: HTTP

    private func request(_ r: URLRequest) async throws -> HTTPResult {
        try ChatGPTError.checkCancel()
        do { return try await http.send(r) } catch {
            try ChatGPTError.checkCancel()
            throw ChatGPTError("unavailable")
        }
    }

    static func json(_ r: HTTPResult) throws -> [String: Any] {
        guard r.body.count <= 2 * 1024 * 1024, let v = JS.record(r.json) else { throw ChatGPTError("invalid-response") }
        return v
    }

    static func ensureOk(_ r: HTTPResult) throws {
        if !r.ok { throw ChatGPTError.provider((try? json(r)) ?? [:], status: r.status) }
    }

    private func form(_ url: String, _ fields: [(String, String)]) -> URLRequest {
        HTTP.request(url, method: "POST", headers: ["Content-Type": "application/x-www-form-urlencoded"], body: Data(Form.encode(fields).utf8))
    }

    static func authEndpoint(_ value: Any?) throws -> String {
        guard let s = JS.text(value), let c = URLComponents(string: s), c.scheme == "https", c.host == "auth.openai.com",
              c.port == nil || c.port == 443, c.user == nil, c.password == nil, c.fragment == nil, c.query == nil,
              let url = c.url else { throw ChatGPTError("auth-failed") }
        return url.absoluteString
    }

    func discover() async throws -> (jwks: String, revocation: String) {
        let r = try await request(HTTP.request("\(Self.issuer)/.well-known/openid-configuration"))
        try Self.ensureOk(r)
        let v = try Self.json(r)
        guard v["issuer"] as? String == Self.issuer else { throw ChatGPTError("auth-failed") }
        return (try Self.authEndpoint(v["jwks_uri"]), try Self.authEndpoint(v["revocation_endpoint"]))
    }

    func verifyIdentity(_ token: String, clientId: String, nonce: String?) async throws -> (subject: String, email: String?) {
        do {
            let meta = try await discover()
            let r = try await request(HTTP.request(meta.jwks))
            try Self.ensureOk(r)
            let jwks = try Self.json(r)
            guard let keys = jwks["keys"] as? [Any], keys.count <= 100 else { throw ChatGPTError("auth-failed") }
            let claims = try JWT.verify(token, jwks: keys, issuer: Self.issuer, audience: clientId, nowMs: nowMs())
            guard let sub = JS.text(claims["sub"], max: 512) else { throw ChatGPTError("auth-failed") }
            if let nonce, claims["nonce"] as? String != nonce { throw ChatGPTError("auth-failed") }
            return (sub, JS.text(claims["email"], max: 256))
        } catch {
            try ChatGPTError.checkCancel()
            throw ChatGPTError("auth-failed")
        }
    }

    /// A token response as stored tokens; `previous` is the set being refreshed.
    func tokens(from v: [String: Any], previous: ChatGPTTokens?) throws -> ChatGPTTokens {
        let failed = ChatGPTError("auth-failed")
        guard let access = JS.text(v["access_token"]), v["token_type"] as? String == "Bearer",
              let expiresIn = JS.finite(v["expires_in"]), expiresIn > 0, expiresIn <= 86_400 else { throw failed }
        if v["refresh_token"] != nil, JS.text(v["refresh_token"]) == nil { throw failed }
        if v["id_token"] != nil, JS.text(v["id_token"]) == nil { throw failed }
        let scopes: [String]? = (v["scope"] as? String).map { $0.split(whereSeparator: { $0.isWhitespace }).map(String.init) } ?? previous?.scopes
        guard let scopes, scopes.count <= 100, scopes.allSatisfy({ JS.text($0, max: 128) != nil }) else { throw failed }
        let refresh = JS.text(v["refresh_token"])
        // A rotating refresh must return its replacement. Never persist an already-spent grant.
        if previous?.refresh != nil, refresh == nil { throw ChatGPTError("reconnect-required") }
        return ChatGPTTokens(access: access, refresh: refresh, id: JS.text(v["id_token"]) ?? previous?.id,
                             expiresAt: nowMs() + expiresIn * 1000, scopes: scopes, earliestRefreshAt: JS.finite(v["earliest_refresh_at"]))
    }

    // MARK: Public operations

    func status() async throws -> ChatGPTStatus {
        try await ChatGPTError.guarded { try await locked { Self.status(try await load()) } }
    }

    func accounts() async throws -> [ChatGPTAccount] {
        try await ChatGPTError.guarded { try await locked { try await load().registrations.map(Self.account) } }
    }

    func selectAccount(_ id: String) async throws -> ChatGPTStatus {
        try await ChatGPTError.guarded {
            try await locked {
                var s = try await load()
                guard s.registrations.contains(where: { $0.id == id }) else { throw ChatGPTError("reconnect-required") }
                ops.stop(account: s.active)
                s.active = id
                s.revision += 1
                try await save(s)
                return Self.status(s)
            }
        }
    }

    /// Omit `accountId` to add a registration; pass it to reconnect. `enablePlan` asks for plan consent.
    func signIn(accountId: String?, enablePlan: Bool, openBrowser: @escaping @Sendable (String) -> Void) async throws -> ChatGPTStatus {
        let free = signingIn.withLock { busy -> Bool in
            if busy { return false }
            busy = true
            return true
        }
        guard free else { throw ChatGPTError("busy") }
        defer { signingIn.withLock { $0 = false } }
        let opID = UUID()
        return try await ops.run(account: accountId, id: opID) { [self] in
            try await ChatGPTError.guarded { try await signInFlow(accountId: accountId, enablePlan: enablePlan, openBrowser: openBrowser, opID: opID) }
        }
    }

    private func signInFlow(accountId: String?, enablePlan: Bool, openBrowser: @escaping @Sendable (String) -> Void, opID: UUID) async throws -> ChatGPTStatus {
        let pending = try await locked { () -> (hostId: String, revision: Int, registration: ChatGPTRegistration?) in
            let s = try await load()
            let r = accountId.flatMap { id in s.registrations.first { $0.id == id } }
            if accountId != nil, r == nil { throw ChatGPTError("reconnect-required") }
            try await save(s)
            return (s.hostId, s.revision, r)
        }
        let auth = try await authorize(hostId: pending.hostId, clientId: pending.registration?.clientId, enablePlan: enablePlan, openBrowser: openBrowser)
        // Keep the issued client even if the code exchange fails, so a retry need not register again.
        let id = try await locked { () -> String in
            try ChatGPTError.checkCancel()
            var s = try await load()
            if s.revision != pending.revision { throw ChatGPTError("canceled") }
            let existing = s.registrations.first { $0.clientId == auth.clientId }
            if let pr = pending.registration, existing?.id != pr.id { throw ChatGPTError("auth-failed") }
            if let existing { return existing.id }
            if s.registrations.count >= 100 { throw ChatGPTError("unsupported") }
            let id = Crypto.uuid()
            s.registrations.append(ChatGPTRegistration(id: id, label: "ChatGPT \(id.prefix(8))", clientId: auth.clientId))
            try await save(s)
            return id
        }
        let response = try await request(form(Self.tokenURL, [("grant_type", "authorization_code"), ("client_id", auth.clientId), ("code", auth.code),
                                                              ("code_verifier", auth.verifier), ("redirect_uri", auth.redirectUri), ("resource", Self.resource)]))
        guard response.ok else { throw ChatGPTError("auth-failed", response.status) }
        let tokens = try tokens(from: try Self.json(response), previous: nil)
        guard let idToken = tokens.id else { throw ChatGPTError("auth-failed") }
        let identity = try await verifyIdentity(idToken, clientId: auth.clientId, nonce: auth.nonce)
        return try await locked {
            try ChatGPTError.checkCancel()
            var s = try await load()
            if s.revision != pending.revision { throw ChatGPTError("canceled") }
            guard let i = s.registrations.firstIndex(where: { $0.id == id }), s.registrations[i].clientId == auth.clientId,
                  s.registrations[i].subject == nil || s.registrations[i].subject == identity.subject else { throw ChatGPTError("auth-failed") }
            s.registrations[i].subject = identity.subject
            s.registrations[i].label = "\(identity.email ?? "ChatGPT") · \(id.prefix(8))"
            s.registrations[i].tokens = tokens
            ops.stop(account: s.active, except: opID)
            s.active = id
            s.revision += 1
            try await save(s)
            return Self.status(s)
        }
    }

    private struct Authorization: Sendable {
        let code: String, clientId: String, verifier: String, nonce: String, redirectUri: String
    }

    private struct Callback: Sendable { let code: String, clientId: String }

    /// The browser authorization: a loopback listener on 127.0.0.1 (any free port) takes the single redirect.
    private func authorize(hostId: String, clientId: String?, enablePlan: Bool, openBrowser: @escaping @Sendable (String) -> Void) async throws -> Authorization {
        try ChatGPTError.checkCancel()
        let state = Crypto.randomBase64URL(32), nonce = Crypto.randomBase64URL(32), verifier = Crypto.randomBase64URL(48)
        let callback = OneShot<Callback>()
        let settled = Locked(false)
        let authority = Locked("")
        let fail: @Sendable (String) -> Void = { code in
            if settled.withLock({ s -> Bool in defer { s = true }; return !s }) { callback.resolve(.failure(ChatGPTError(code))) }
        }
        let app = appName
        let server = LoopbackServer { req in
            if settled.current || req.method != "GET" || req.host != authority.current || req.target.utf16.count > 8192 {
                return (.text(400, "Invalid callback."), nil)
            }
            guard let url = CallbackURL(target: req.target) else { return (.text(400, "Invalid callback."), nil) }
            if url.path != "/auth/callback" { return (.text(404, "Not found."), nil) }
            if ["state", "code", "client_id", "error"].contains(where: { url.all($0).count > 1 }) || !Crypto.equal(url.first("state"), state) {
                fail("auth-failed")
                return (.text(400, "Sign-in could not be verified."), nil)
            }
            if url.has("error") {
                fail("auth-failed")
                return (.text(400, "Sign-in was not completed."), nil)
            }
            let code = url.first("code"), chosen = url.first("client_id") ?? clientId
            guard let code = JS.text(code, max: 4096), let cid = JS.text(chosen, max: 512), cid != "dynamic_agent_client",
                  clientId == nil || cid == clientId else {
                fail("auth-failed")
                return (.text(400, "Sign-in could not be verified."), nil)
            }
            guard settled.withLock({ s -> Bool in defer { s = true }; return !s }) else { return (.text(400, "Invalid callback."), nil) }
            return (.returnPage(provider: "ChatGPT", app: app), { callback.resolve(.success(Callback(code: code, clientId: cid))) })
        }
        let timeout = signInTimeout
        let timer = Task { try? await Task.sleep(nanoseconds: UInt64(timeout * 1e9)); if !Task.isCancelled { fail("canceled") } }
        defer {
            timer.cancel()
            server.stop()
        }
        do {
            let port: UInt16
            do { port = try await server.listen(host: "127.0.0.1", port: 0) } catch { throw ChatGPTError("auth-failed") }
            authority.withLock { $0 = "127.0.0.1:\(port)" }
            let redirectUri = "http://127.0.0.1:\(port)/auth/callback"
            var params: [(String, String)] = [
                ("client_id", clientId ?? "dynamic_agent_client"), ("ext_agent_host_id", hostId), ("response_type", "code"),
                ("redirect_uri", redirectUri), ("scope", Self.scopes), ("resource", Self.resource), ("state", state), ("nonce", nonce),
                ("code_challenge_method", "S256"), ("code_challenge", Crypto.s256(verifier)),
            ]
            if clientId == nil { params.append(("agent_name_hint", appName)) }
            if enablePlan { params.append(("prompt", "consent")) }
            try ChatGPTError.checkCancel()
            // No id_token_hint: the URL is public and may be logged by whatever opens it.
            openBrowser(Form.url(Self.authorizeURL, params))
            let result = try await callback.value(onCancel: { ChatGPTError("canceled") })
            try ChatGPTError.checkCancel()
            return Authorization(code: result.code, clientId: result.clientId, verifier: verifier, nonce: nonce, redirectUri: redirectUri)
        } catch {
            try ChatGPTError.checkCancel()
            if let e = error as? ChatGPTError { throw e }
            throw ChatGPTError("auth-failed")
        }
    }

    /// The access token set for `id`, refreshed when it expires within a minute. A rotating grant is finished and
    /// saved even if the caller cancels meanwhile.
    private func credential(_ id: String) async throws -> ChatGPTTokens {
        try await locked {
            let s = try await load()
            guard let i = s.registrations.firstIndex(where: { $0.id == id }), let t = s.registrations[i].tokens else { throw ChatGPTError("reconnect-required") }
            guard Self.planEnabled(t) else { throw ChatGPTError("consent-required") }
            if t.expiresAt > nowMs() + 60_000 { return t }
            guard let refresh = t.refresh else { throw ChatGPTError("reconnect-required") }
            let next = try await Task { try await self.rotate(s, index: i, current: t, refresh: refresh) }.value
            try ChatGPTError.checkCancel()
            guard Self.planEnabled(next) else { throw ChatGPTError("consent-required") }
            return next
        }
    }

    private func rotate(_ state: ChatGPTState, index i: Int, current t: ChatGPTTokens, refresh: String) async throws -> ChatGPTTokens {
        var s = state
        let r = s.registrations[i]
        let response = try await request(form(Self.tokenURL, [("grant_type", "refresh_token"), ("client_id", r.clientId),
                                                              ("refresh_token", refresh), ("resource", Self.resource)]))
        if !response.ok {
            let body = (try? Self.json(response)) ?? [:]
            if Self.terminalRefresh.contains(body["error"] as? String ?? "") {
                s.registrations[i].tokens = nil
                try await save(s)
                throw ChatGPTError("reconnect-required", response.status)
            }
            throw ChatGPTError("unavailable", response.status)
        }
        let next: ChatGPTTokens
        do {
            let body = try Self.json(response)
            next = try tokens(from: body, previous: t)
            if let idToken = JS.text(body["id_token"]) {
                let identity = try await verifyIdentity(idToken, clientId: r.clientId, nonce: nil)
                if identity.subject != r.subject { throw ChatGPTError("auth-failed") }
            }
        } catch {
            // A successful exchange may have consumed the old grant even if its response is malformed.
            s.registrations[i].tokens = nil
            try await save(s)
            throw ChatGPTError("reconnect-required")
        }
        s.registrations[i].tokens = next
        try await save(s)
        return next
    }

    /// Runs `body` for the active account; a sign-out or account switch while it runs makes the result `canceled`.
    private func provider<T: Sendable>(_ body: @escaping @Sendable (ChatGPTTokens) async throws -> T) async throws -> T {
        try ChatGPTError.checkCancel()
        let (id, revision) = try await ChatGPTError.guarded {
            try await locked { () -> (String, Int) in
                let s = try await load()
                guard let a = s.active else { throw ChatGPTError("reconnect-required") }
                return (a, s.revision)
            }
        }
        return try await ops.run(account: id) { [self] in
            try await ChatGPTError.guarded {
                let t = try await credential(id)
                try ChatGPTError.checkCancel()
                try await locked { if try await load().revision != revision { throw ChatGPTError("canceled") } }
                let value = try await body(t)
                try ChatGPTError.checkCancel()
                try await locked {
                    let s = try await load()
                    if s.revision != revision || s.active != id || s.registrations.first(where: { $0.id == id })?.tokens == nil { throw ChatGPTError("canceled") }
                }
                return value
            }
        }
    }

    /// Signs out locally and asks the provider to revoke the refresh grant; returns whether revocation was confirmed.
    @discardableResult
    func disconnect() async throws -> Bool {
        // Cancel a pending sign-in and in-flight requests at once, including one waiting on a refresh.
        ops.stopAll()
        return try await ChatGPTError.guarded {
            try await locked {
                var s = try await load()
                s.revision += 1
                guard let i = s.registrations.firstIndex(where: { $0.id == s.active }), let t = s.registrations[i].tokens else {
                    try await save(s)
                    return true
                }
                var revoked = t.refresh == nil
                if let refresh = t.refresh {
                    do {
                        let meta = try await discover()
                        let r = try await request(form(meta.revocation, [("token", refresh), ("token_type_hint", "refresh_token"),
                                                                         ("client_id", s.registrations[i].clientId)]))
                        revoked = r.status == 200
                    } catch { revoked = false }
                }
                s.registrations[i].tokens = nil
                try await save(s)
                return revoked
            }
        }
    }

    func listModels() async throws -> [BYOSModel] {
        try await provider { [self] t in
            let r = try await request(HTTP.request("\(Self.resource)/models", headers: ["Authorization": "Bearer \(t.access)", "Accept": "application/json"]))
            try Self.ensureOk(r)
            guard let rows = try Self.json(r)["models"] as? [Any] else { throw ChatGPTError("invalid-response") }
            var seen = Set<String>()
            var models: [BYOSModel] = []
            for case let m as [String: Any] in rows {
                guard let slug = JS.text(m["slug"], max: 128), !JS.hasWhitespace(slug), m["visibility"] as? String == "list", !seen.contains(slug) else { continue }
                models.append(BYOSModel(id: slug, name: JS.text(m["display_name"], max: 256) ?? slug))
                seen.insert(slug)
            }
            if models.isEmpty { throw ChatGPTError("unsupported") }
            return models
        }
    }

    func generate(model: String, input: String, instructions: String?, onProgress: (@Sendable (ChatGPTProgress) -> Void)?) async throws -> String {
        try await provider { [self] t in
            guard JS.text(model, max: 128) != nil, !JS.hasWhitespace(model), !JS.trim(input).isEmpty, input.utf16.count <= 1_000_000,
                  (instructions?.utf16.count ?? 0) <= 1_000_000 else { throw ChatGPTError("unsupported") }
            var body: [String: Any] = ["model": model, "input": [["role": "user", "content": [["type": "input_text", "text": input]]]],
                                       "store": false, "stream": true]
            if let instructions, !instructions.isEmpty { body["instructions"] = instructions }
            let req = HTTP.request("\(Self.resource)/responses", method: "POST",
                                   headers: ["Authorization": "Bearer \(t.access)", "Content-Type": "application/json", "Accept": "text/event-stream"],
                                   body: JS.data(body), timeout: 600)
            let stream: HTTPStream
            do { stream = try await http.open(req) } catch {
                try ChatGPTError.checkCancel()
                throw ChatGPTError("unavailable")
            }
            if !stream.ok {
                let data = (try? await stream.readAll()) ?? Data()
                throw ChatGPTError.provider(JS.record(JS.parse(data)) ?? [:], status: stream.status)
            }
            defer { stream.bytes.task.cancel() }
            return try await ChatGPTStreamReader.read(stream.bytes, secrets: [t.access, t.refresh ?? "", t.id ?? ""], onProgress: onProgress)
        }
    }
}
