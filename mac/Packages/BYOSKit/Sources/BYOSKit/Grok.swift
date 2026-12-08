import Foundation

/// xAI (Grok subscription) OAuth: the public Grok CLI client's constants, request builders and strict parsers
/// (byos-core xai-oauth).
enum XAIOAuth {
    static let clientID = "b1a00492-073a-47ea-816f-4c329264a828"
    static let deviceCodeURL = "https://auth.x.ai/oauth2/device/code"
    static let tokenURL = "https://auth.x.ai/oauth2/token"
    static let scope = "openid profile email offline_access grok-cli:access api:access"
    static let deviceCodeGrant = "urn:ietf:params:oauth:grant-type:device_code"
    /// Refresh when the access token has less than this left.
    static let refreshWindowMs: Double = 300_000
    static let defaultLifetimeSeconds: Double = 3600
    static let deviceMaxWaitSeconds: Double = 900
    static let deviceDefaultExpiresSeconds: Double = 300
    static let slowDownSeconds: Double = 5
    static let maxLifetimeSeconds: Double = 365 * 24 * 60 * 60
    /// Exactly these headers; nothing else.
    static let formHeaders = ["Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json"]

    enum Request: Sendable, Equatable {
        case deviceStart
        case deviceCode(String)
        case refresh(String)
    }

    /// Form fields in canonical order.
    static func fields(_ r: Request) -> [(String, String)] {
        switch r {
        case .deviceStart: [("client_id", clientID), ("scope", scope)]
        case .deviceCode(let code): [("grant_type", deviceCodeGrant), ("client_id", clientID), ("device_code", code)]
        case .refresh(let token): [("grant_type", "refresh_token"), ("refresh_token", token), ("client_id", clientID)]
        }
    }

    static func body(_ r: Request) -> String { Form.encode(fields(r)) }
    static func url(_ r: Request) -> String { r == .deviceStart ? deviceCodeURL : tokenURL }

    struct Tokens: Sendable, Equatable {
        var accessToken: String
        var refreshToken: String?
        var idToken: String?
        var expiresAt: Double
    }

    private static func tokenText(_ x: Any?) -> String? { JS.text(x, max: 32_768) }
    private static func seconds(_ x: Any?) -> Double? { JS.finite(x).flatMap { $0 > 0 ? $0 : nil } }

    /// A missing refresh_token keeps `previousRefreshToken`; a missing or non-positive expires_in means 3600 s.
    static func parseTokens(_ payload: Any?, previousRefreshToken: String? = nil, nowMs: Double) -> Tokens? {
        guard let p = JS.record(payload), let access = tokenText(p["access_token"]) else { return nil }
        let lifetime = min(seconds(p["expires_in"]) ?? defaultLifetimeSeconds, maxLifetimeSeconds)
        return Tokens(accessToken: access, refreshToken: tokenText(p["refresh_token"]) ?? previousRefreshToken,
                      idToken: tokenText(p["id_token"]), expiresAt: nowMs + lifetime * 1000)
    }

    struct DeviceStart: Sendable, Equatable {
        var deviceCode: String
        var userCode: String
        var verificationUri: String
        var verificationUriComplete: String?
        var intervalSeconds: Double
        var expiresAt: Double
    }

    static func safeHTTPS(_ x: Any?) -> String? {
        guard let s = x as? String, !s.isEmpty, s.utf16.count <= 2048, s == JS.trim(s), !JS.hasControl(s),
              let c = URLComponents(string: s), c.scheme?.lowercased() == "https", c.host?.isEmpty == false, c.user == nil, c.password == nil
        else { return nil }
        return s
    }

    /// Interval defaults to 5 s (at least 1 s); expires_in to 300 s, capped at 900 s.
    static func parseDeviceStart(_ payload: Any?, nowMs: Double) -> DeviceStart? {
        guard let p = JS.record(payload), let device = tokenText(p["device_code"]), let user = tokenText(p["user_code"]), user.utf16.count <= 256,
              let uri = safeHTTPS(p["verification_uri"]) else { return nil }
        let expires = min(seconds(p["expires_in"]) ?? deviceDefaultExpiresSeconds, deviceMaxWaitSeconds)
        return DeviceStart(deviceCode: device, userCode: user, verificationUri: uri, verificationUriComplete: safeHTTPS(p["verification_uri_complete"]),
                           intervalSeconds: max(1, seconds(p["interval"]) ?? 5), expiresAt: nowMs + expires * 1000)
    }

    enum PollOutcome: String { case pending, slowDown = "slow_down", declined, expired, failed }

    static func classifyPoll(status: Int, body: Any?) -> PollOutcome {
        switch JS.record(body)?["error"] as? String ?? "" {
        case "authorization_pending": .pending
        case "slow_down": .slowDown
        case "access_denied", "authorization_denied": .declined
        case "expired_token": .expired
        default: .failed
        }
    }

    /// 400 and 401 mean the grant is dead; everything else may pass.
    static func refreshFailureIsFatal(_ status: Int) -> Bool { status == 400 || status == 401 }
}

struct GrokError: FixedTextError, Equatable {
    let code: String
    let status: Int?
    init(_ code: String, _ status: Int?) {
        self.code = code
        self.status = status
    }
    init(_ code: String) { self.init(code, nil) }

    static let messages: [String: String] = [
        "storage-unavailable": "Grok credentials could not be read or saved in protected storage.",
        "auth-failed": "Grok sign-in could not be verified. Try again.",
        "declined": "Grok sign-in was declined.",
        "expired": "The Grok sign-in code expired. Start again.",
        "reconnect-required": "Sign in with Grok again.",
        "unavailable": "Grok is temporarily unavailable. Try again later.",
        "invalid-response": "Grok did not return a valid response.",
        "canceled": "Grok request canceled.",
        "busy": "Another Grok operation is active. Try again after it finishes.",
    ]
    var message: String { Self.messages[code] ?? Self.messages["unavailable"]! }
}

struct GrokTokens: Codable, Sendable, Equatable {
    var access: String
    var refresh: String?
    var idToken: String?
    var expiresAt: Double
    var label: String?
}

struct GrokState: Codable, Sendable, Equatable {
    var version: Int
    var tokens: GrokTokens?
}

/// Grok (SuperGrok) subscription client (byos-grok-local): RFC 8628 device-code sign-in, Keychain-held tokens and
/// direct refresh against auth.x.ai.
final class GrokClient: Sendable {
    static let recordKey = "byos.grok"
    static let requestTimeout: Double = 20

    let store: any BYOSSecretStore
    let http: HTTP
    let nowMs: @Sendable () -> Double
    let sleep: @Sendable (Double) async throws -> Void
    private let lock = AsyncLock()
    private let signingIn = Locked(false)

    init(store: any BYOSSecretStore, http: HTTP, nowMs: @escaping @Sendable () -> Double, sleep: @escaping @Sendable (Double) async throws -> Void) {
        self.store = store
        self.http = http
        self.nowMs = nowMs
        self.sleep = sleep
    }

    static func parseState(_ raw: String?) throws -> GrokState {
        guard let raw else { return GrokState(version: 1) }
        let bad = GrokError("storage-unavailable")
        guard let s = try? JSONDecoder().decode(GrokState.self, from: Data(raw.utf8)), s.version == 1 else { throw bad }
        if let t = s.tokens {
            guard JS.text(t.access) != nil, t.refresh.map({ JS.text($0) != nil }) ?? true, t.idToken.map({ JS.text($0) != nil }) ?? true,
                  t.expiresAt.isFinite, t.label.map({ JS.text($0, max: 320) != nil }) ?? true else { throw bad }
        }
        return s
    }

    /// The id_token's `email` claim, unverified (display only).
    static func email(fromIdToken token: String?) -> String? {
        guard let token else { return nil }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count > 1, let data = Data(base64URL: String(parts[1])) else { return nil }
        return JS.text(JS.record(JS.parse(data))?["email"], max: 256)
    }

    static func status(_ s: GrokState) -> (connected: Bool, label: String?) {
        guard let t = s.tokens else { return (false, nil) }
        return (true, t.label ?? email(fromIdToken: t.idToken) ?? "Grok subscription")
    }

    private func load() async throws -> GrokState {
        let raw: String?
        do { raw = try await store.get(Self.recordKey) } catch { throw GrokError("storage-unavailable") }
        return try Self.parseState(raw)
    }

    private func save(_ s: GrokState) async throws {
        do { try await store.set(Self.recordKey, String(decoding: try JSONEncoder().encode(s), as: UTF8.self)) } catch {
            throw GrokError("storage-unavailable")
        }
    }

    private func locked<T>(_ body: () async throws -> T) async throws -> T { try await lock.run(body) }

    /// One form POST to auth.x.ai. The body is parsed as JSON when possible, `{}` otherwise. Never redirects.
    func postForm(_ r: XAIOAuth.Request) async throws -> (ok: Bool, status: Int, body: Any) {
        try GrokError.checkCancel()
        let req = HTTP.request(XAIOAuth.url(r), method: "POST", headers: XAIOAuth.formHeaders, body: Data(XAIOAuth.body(r).utf8),
                               timeout: Self.requestTimeout)
        let res: HTTPResult
        do { res = try await http.send(req) } catch {
            try GrokError.checkCancel()
            throw GrokError("unavailable")
        }
        return (res.ok, res.status, res.json ?? [String: Any]())
    }

    /// Starts the flow, reports the verification URL and user code, and polls until approved.
    func deviceSignIn(onCode: @Sendable (_ verificationURL: String, _ userCode: String) -> Void) async throws -> XAIOAuth.Tokens {
        let start = try await postForm(.deviceStart)
        guard start.ok, let device = XAIOAuth.parseDeviceStart(start.body, nowMs: nowMs()) else { throw GrokError("unavailable", start.status) }
        onCode(device.verificationUriComplete ?? device.verificationUri, device.userCode)
        var wait = device.intervalSeconds
        while nowMs() < device.expiresAt {
            do { try await sleep(wait) } catch { throw GrokError("canceled") }
            try GrokError.checkCancel()
            let poll = try await postForm(.deviceCode(device.deviceCode))
            if poll.ok {
                guard let tokens = XAIOAuth.parseTokens(poll.body, nowMs: nowMs()) else { throw GrokError("auth-failed", poll.status) }
                return tokens
            }
            switch XAIOAuth.classifyPoll(status: poll.status, body: poll.body) {
            case .pending: continue
            case .slowDown: wait += XAIOAuth.slowDownSeconds
            case .declined: throw GrokError("declined", poll.status)
            case .expired: throw GrokError("expired", poll.status)
            case .failed: throw GrokError("auth-failed", poll.status)
            }
        }
        throw GrokError("expired")
    }

    // MARK: Public operations

    func status() async throws -> (connected: Bool, label: String?) {
        try await GrokError.guarded { try await locked { Self.status(try await load()) } }
    }

    func signIn(onCode: @escaping @Sendable (_ verificationURL: String, _ userCode: String) -> Void) async throws -> (connected: Bool, label: String?) {
        let free = signingIn.withLock { busy -> Bool in
            if busy { return false }
            busy = true
            return true
        }
        guard free else { throw GrokError("busy") }
        defer { signingIn.withLock { $0 = false } }
        return try await GrokError.guarded {
            let t = try await deviceSignIn(onCode: onCode)
            let stored = GrokTokens(access: t.accessToken, refresh: t.refreshToken, idToken: t.idToken, expiresAt: t.expiresAt)
            return try await locked {
                let s = GrokState(version: 1, tokens: stored)
                try await save(s)
                return Self.status(s)
            }
        }
    }

    func disconnect() async throws {
        try await GrokError.guarded { try await locked { try await save(GrokState(version: 1)) } }
    }

    /// A usable access token, refreshed when it expires within 5 minutes. With `rejected` (the token the API just
    /// refused with 401) it refreshes now unless another caller already rotated it. A refresh answered 400/401 deletes
    /// the tokens (`reconnect-required`); other refresh failures keep a token that is still valid.
    func accessToken(rejected: String? = nil) async throws -> String {
        try await GrokError.guarded {
            try await locked {
                var s = try await load()
                guard let t = s.tokens else { throw GrokError("reconnect-required") }
                let now = nowMs()
                let fresh = t.expiresAt > now + XAIOAuth.refreshWindowMs
                if rejected == nil ? fresh : (t.access != rejected && t.expiresAt > now + 60_000) { return t.access }
                guard let refresh = t.refresh else {
                    if rejected != nil || t.expiresAt <= now {
                        s.tokens = nil
                        try await save(s)
                        throw GrokError("reconnect-required")
                    }
                    return t.access
                }
                // The grant may rotate: finish and persist the replacement even if this caller cancels meanwhile.
                let outcome = try await Task { () -> String in
                    let result: (ok: Bool, status: Int, body: Any)
                    do { result = try await self.postForm(.refresh(refresh)) } catch {
                        if rejected == nil, t.expiresAt > self.nowMs() { return t.access }
                        throw error
                    }
                    if !result.ok {
                        if XAIOAuth.refreshFailureIsFatal(result.status) {
                            try await self.save(GrokState(version: 1))
                            throw GrokError("reconnect-required", result.status)
                        }
                        if rejected == nil, t.expiresAt > self.nowMs() { return t.access }
                        throw GrokError("unavailable", result.status)
                    }
                    guard let next = XAIOAuth.parseTokens(result.body, previousRefreshToken: refresh, nowMs: self.nowMs()) else {
                        if rejected == nil, t.expiresAt > self.nowMs() { return t.access }
                        throw GrokError("invalid-response")
                    }
                    try await self.save(GrokState(version: 1, tokens: GrokTokens(access: next.accessToken, refresh: next.refreshToken,
                                                                                 idToken: next.idToken ?? t.idToken, expiresAt: next.expiresAt, label: t.label)))
                    return next.accessToken
                }.value
                try GrokError.checkCancel()
                return outcome
            }
        }
    }

    /// Runs `fn` with an access token; when it fails with HTTP 401, refreshes once and retries once.
    func run<T>(_ fn: (String) async throws -> T) async throws -> T {
        let access = try await accessToken()
        do { return try await fn(access) } catch {
            guard (error as? ProviderRequestError)?.status == 401 else { throw error }
            return try await fn(try await accessToken(rejected: access))
        }
    }

    /// Adopts tokens the app already holds. Replaces any stored sign-in.
    func importTokens(access: String, refresh: String?, expiresAt: Double, label: String? = nil) async throws -> (connected: Bool, label: String?) {
        try await GrokError.guarded {
            guard JS.text(access) != nil, refresh.map({ JS.text($0) != nil }) ?? true, expiresAt.isFinite,
                  label.map({ JS.text($0, max: 320) != nil }) ?? true else { throw GrokError("invalid-response") }
            return try await locked {
                let s = GrokState(version: 1, tokens: GrokTokens(access: access, refresh: refresh, expiresAt: expiresAt, label: label))
                try await save(s)
                return Self.status(s)
            }
        }
    }
}
