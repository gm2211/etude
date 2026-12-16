import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The ChatGPT code sign-in for iOS and macOS apps: the device-code sign-in the Codex CLI uses
/// (`codex login --device-auth`), the Swift side of `@byos/codex` `codex()`. It needs no plan-usage
/// permission from the account's workspace, which the official Sign in with ChatGPT
/// (`ChatGPTSignIn`) does: some accounts stop on OpenAI's page with "A required permission is
/// unavailable" (Giulio, 2026-12-08). It reuses the Codex CLI's public client id, which OpenAI asks
/// other apps not to do, so OpenAI could turn it off; keep `ChatGPTSignIn` offered beside it
/// (`ChatGPTSignInChoices`). Requests go to the Codex backend at chatgpt.com, directly from the app.
public enum CodexOAuth {
    public static let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"
    public static let verificationURL = URL(string: "https://auth.openai.com/codex/device")!
    public static let userCodeURL = URL(string: "https://auth.openai.com/api/accounts/deviceauth/usercode")!
    public static let deviceTokenURL = URL(string: "https://auth.openai.com/api/accounts/deviceauth/token")!
    public static let tokenURL = URL(string: "https://auth.openai.com/oauth/token")!
    public static let deviceRedirectURI = "https://auth.openai.com/deviceauth/callback"
    /// The Codex release whose wire shape this follows; same value as `CODEX_CLIENT_VERSION`.
    public static let clientVersion = "0.161.0"
    public static let responsesURL = URL(string: "https://chatgpt.com/backend-api/codex/responses")!
    public static let modelsURL = URL(string: "https://chatgpt.com/backend-api/codex/models?client_version=\(clientVersion)")!
    /// Longest a code stays valid, and the default.
    public static let maxCodeLifetime: TimeInterval = 900
    /// Tokens are refreshed when they have less than this left.
    public static let refreshWindow: TimeInterval = 300

    /// A started sign-in: the code the person enters at `pageToOpen`.
    public struct DeviceStart: Equatable, Sendable {
        public var deviceAuthID: String
        public var userCode: String
        public var interval: TimeInterval
        public var expiresAt: Date
        public var pageToOpen: URL { CodexOAuth.verificationURL }

        public init(deviceAuthID: String, userCode: String, interval: TimeInterval, expiresAt: Date) {
            self.deviceAuthID = deviceAuthID
            self.userCode = userCode
            self.interval = interval
            self.expiresAt = expiresAt
        }
    }

    // MARK: requests

    static func jsonRequest(_ url: URL, _ body: [String: String]) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }

    static func formRequest(_ fields: [(String, String)]) -> URLRequest {
        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(formURLEncoded(fields).utf8)
        return request
    }

    public static func userCodeRequest() -> URLRequest { jsonRequest(userCodeURL, ["client_id": clientID]) }

    public static func pollRequest(_ start: DeviceStart) -> URLRequest {
        jsonRequest(deviceTokenURL, ["device_auth_id": start.deviceAuthID, "user_code": start.userCode])
    }

    public static func exchangeRequest(code: String, verifier: String) -> URLRequest {
        formRequest([("grant_type", "authorization_code"), ("code", code), ("code_verifier", verifier),
                     ("redirect_uri", deviceRedirectURI), ("client_id", clientID)])
    }

    public static func refreshRequest(refreshToken: String) -> URLRequest {
        formRequest([("grant_type", "refresh_token"), ("refresh_token", refreshToken), ("client_id", clientID)])
    }

    // MARK: replies

    static func object(_ data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    static func token(_ value: Any?, max: Int = 16_384) -> String? {
        guard let text = value as? String, !text.isEmpty, text.count <= max,
              text.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }
        return text
    }

    static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let text = value as? String { return Double(text) }
        return nil
    }

    public static func parseDeviceStart(_ data: Data, now: Date = Date()) -> DeviceStart? {
        guard let json = object(data),
              let id = token(json["device_auth_id"], max: 2048),
              let code = token(json["user_code"] ?? json["usercode"], max: 128) else { return nil }
        let interval = number(json["interval"]).flatMap { $0 > 0 ? $0 : nil } ?? 5
        let lifetime = number(json["expires_in"]).flatMap { $0 > 0 ? $0 : nil } ?? maxCodeLifetime
        return DeviceStart(deviceAuthID: id, userCode: code,
                           interval: min(max(interval, 3), maxCodeLifetime),
                           expiresAt: now.addingTimeInterval(min(lifetime, maxCodeLifetime)))
    }

    /// The approved code and its PKCE verifier.
    public struct Approval: Equatable, Sendable {
        public var code: String
        public var verifier: String
    }

    public static func parseApproval(_ data: Data) -> Approval? {
        guard let json = object(data),
              let code = token(json["authorization_code"]),
              let verifier = token(json["code_verifier"]) else { return nil }
        return Approval(code: code, verifier: verifier)
    }

    /// Tokens from the token endpoint. A refresh may leave out the refresh and ID tokens: the
    /// previous ones stay.
    public static func parseTokens(_ data: Data, previous: OAuthTokens? = nil, now: Date = Date()) -> OAuthTokens? {
        guard let json = object(data), let access = token(json["access_token"]),
              let refresh = token(json["refresh_token"]) ?? previous?.refreshToken else { return nil }
        let idToken = token(json["id_token"]) ?? previous?.idToken
        let expiresAt: Date
        if let seconds = number(json["expires_in"]), seconds > 0 {
            expiresAt = now.addingTimeInterval(min(seconds, 365 * 24 * 3600))
        } else if let exp = number(ChatGPTOAuth.claims(ofJWT: access)?["exp"]), exp > 0 {
            expiresAt = Date(timeIntervalSince1970: exp)
        } else {
            expiresAt = now.addingTimeInterval(1800)
        }
        let email = idToken.flatMap { ChatGPTOAuth.claims(ofJWT: $0)?["email"] as? String } ?? previous?.accountEmail
        return OAuthTokens(accessToken: access, refreshToken: refresh, idToken: idToken, expiresAt: expiresAt, accountEmail: email)
    }

    /// The ChatGPT account the tokens are for: the Codex backend's `ChatGPT-Account-Id`.
    public static func accountID(_ tokens: OAuthTokens) -> String? {
        for jwt in [tokens.idToken, tokens.accessToken].compactMap({ $0 }) {
            guard let auth = ChatGPTOAuth.claims(ofJWT: jwt)?["https://api.openai.com/auth"] as? [String: Any] else { continue }
            if let id = (auth["chatgpt_account_id"] ?? auth["account_id"]) as? String,
               !id.isEmpty, id.count <= 512, !id.contains("\n"), !id.contains("\r") { return id }
        }
        return nil
    }

    // MARK: the Codex backend

    /// Authorization, account and Codex client headers for a backend request. `appName` goes in the
    /// User-Agent after the Codex client name.
    public static func applyHeaders(to request: inout URLRequest, tokens: OAuthTokens, accept: String, appName: String) {
        request.setValue("Bearer \(tokens.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let account = accountID(tokens) { request.setValue(account, forHTTPHeaderField: "ChatGPT-Account-Id") }
        request.setValue("codex_cli_rs", forHTTPHeaderField: "originator")
        request.setValue(clientVersion, forHTTPHeaderField: "version")
        request.setValue("codex_cli_rs/\(clientVersion) (\(appName))", forHTTPHeaderField: "User-Agent")
    }

    /// The Responses body the Codex backend takes: no tools, `store: false`, `stream: true`.
    public static func body(model: String, instructions: String, input: [[String: Any]]) -> [String: Any] {
        [
            "model": model,
            "instructions": instructions,
            "input": input,
            "tools": [[String: Any]](),
            "tool_choice": "auto",
            "parallel_tool_calls": false,
            "store": false,
            "stream": true,
            "include": ["reasoning.encrypted_content"],
        ]
    }

    /// A streamed Responses request to the Codex backend; read it with `ChatGPTResponses.Stream`.
    public static func responsesRequest(model: String, instructions: String, input: [[String: Any]], tokens: OAuthTokens, appName: String) throws -> URLRequest {
        var request = URLRequest(url: responsesURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyHeaders(to: &request, tokens: tokens, accept: "text/event-stream", appName: appName)
        request.httpBody = try JSONSerialization.data(withJSONObject: body(model: model, instructions: instructions, input: input))
        return request
    }

    public static func modelsRequest(tokens: OAuthTokens, appName: String) -> URLRequest {
        var request = URLRequest(url: modelsURL)
        request.timeoutInterval = 15
        applyHeaders(to: &request, tokens: tokens, accept: "application/json", appName: appName)
        return request
    }

    public struct Model: Equatable, Sendable {
        public var id: String
        public var displayName: String
    }

    /// `{"models":[{slug, display_name, visibility, supported_in_api}]}`: listed models the API can
    /// call, in the backend's order, without duplicates.
    public static func parseModels(_ data: Data) -> [Model] {
        guard let models = object(data)?["models"] as? [[String: Any]] else { return [] }
        var seen = Set<String>()
        return models.compactMap { model in
            guard let slug = token(model["slug"] ?? model["id"], max: 128), seen.insert(slug.lowercased()).inserted else { return nil }
            if (model["supported_in_api"] as? Bool) == false { return nil }
            if let visibility = (model["visibility"] as? String)?.lowercased(), visibility != "list" { return nil }
            let name = (model["display_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return Model(id: slug, displayName: name?.isEmpty == false ? name! : slug)
        }
    }

    /// A sentence for a failed backend request.
    public static func errorMessage(status: Int, data: Data) -> String {
        let json = object(data)
        let error = json?["error"] as? [String: Any]
        let kind = (error?["type"] as? String) ?? (error?["code"] as? String)
        if kind == "usage_limit_reached" || kind == "usage_not_included" || status == 429 {
            return "Your ChatGPT plan's Codex limit is used up. Wait for it to reset, or choose another service."
        }
        switch status {
        case 401: return CodexOAuthError.signInExpired.errorDescription!
        case 403: return "This ChatGPT account can't use the selected model. Pick another model."
        case 500...599: return "ChatGPT is temporarily unavailable. Try again shortly."
        default: return "ChatGPT request failed (\(status))."
        }
    }
}

public enum CodexOAuthError: LocalizedError, Equatable, Sendable {
    case malformedResponse
    case expired
    case rejected(status: Int)
    case signInExpired
    case accountChanged

    public var errorDescription: String? {
        switch self {
        case .malformedResponse: "ChatGPT sent a reply this app couldn't read. Try signing in again."
        case .expired: "The ChatGPT code expired before it was approved. Start again."
        case .rejected(let status): "ChatGPT sign-in could not be completed (\(status)). Try again."
        case .signInExpired: "ChatGPT sign-in expired. Sign in again."
        case .accountChanged: "The ChatGPT account changed. Sign in again."
        }
    }
}

/// The code sign-in client: start, poll, exchange, and a single-flight refresh (OpenAI rotates
/// refresh tokens, so two refreshes at once would sign the person out).
///
/// ```swift
/// let codex = CodexSignIn(store: KeychainTokenStore(service: "com.example.app.chatgpt-codex"))
/// let start = try await codex.begin()      // show start.userCode, open start.pageToOpen
/// try await codex.complete(start)          // polls; saves the tokens
/// let tokens = try await codex.validTokens()
/// ```
public actor CodexSignIn {
    public nonisolated let store: TokenStore
    let send: HTTPSend
    let sleep: @Sendable (TimeInterval) async throws -> Void
    let now: @Sendable () -> Date
    private var refreshing: Task<OAuthTokens, Error>?

    public init(
        store: TokenStore,
        send: @escaping HTTPSend = urlSessionSend,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.send = send
        self.sleep = sleep
        self.now = now
    }

    public nonisolated var isSignedIn: Bool { store.load() != nil }
    public nonisolated func signOut() { store.clear() }

    static func status(_ response: URLResponse) -> Int { (response as? HTTPURLResponse)?.statusCode ?? -1 }

    public func begin() async throws -> CodexOAuth.DeviceStart {
        let (data, response) = try await send(CodexOAuth.userCodeRequest())
        let status = Self.status(response)
        guard (200..<300).contains(status) else { throw CodexOAuthError.rejected(status: status) }
        guard let start = CodexOAuth.parseDeviceStart(data, now: now()) else { throw CodexOAuthError.malformedResponse }
        return start
    }

    /// Polls until the person approves or the code expires, then saves the tokens. 403 and 404 mean
    /// not approved yet; a dropped connection while the app was in the background keeps polling.
    @discardableResult
    public func complete(_ start: CodexOAuth.DeviceStart) async throws -> OAuthTokens {
        while now() < start.expiresAt {
            try await sleep(start.interval)
            try Task.checkCancellation()
            // Locals set inside the do/catch, never a tuple out of it (swiftlang/swift#93208).
            var polledData = Data()
            var polledResponse: URLResponse?
            do {
                let reply = try await send(CodexOAuth.pollRequest(start))
                polledData = reply.0
                polledResponse = reply.1
            } catch let error where isTransientNetworkError(error) {
                continue
            }
            guard let response = polledResponse else { continue }
            let status = Self.status(response)
            if status == 403 || status == 404 { continue }
            guard (200..<300).contains(status) else { throw CodexOAuthError.rejected(status: status) }
            guard let approval = CodexOAuth.parseApproval(polledData) else { throw CodexOAuthError.malformedResponse }
            let (tokenData, tokenResponse) = try await send(CodexOAuth.exchangeRequest(code: approval.code, verifier: approval.verifier))
            let tokenStatus = Self.status(tokenResponse)
            guard (200..<300).contains(tokenStatus) else { throw CodexOAuthError.rejected(status: tokenStatus) }
            guard let tokens = CodexOAuth.parseTokens(tokenData, now: now()) else { throw CodexOAuthError.malformedResponse }
            store.save(tokens)
            return tokens
        }
        throw CodexOAuthError.expired
    }

    /// Refreshes the stored tokens; concurrent callers share one request. A refusal (400, 401, 403)
    /// or a refresh naming another account clears the store.
    @discardableResult
    public func refresh() async throws -> OAuthTokens {
        if let refreshing { return try await refreshing.value }
        guard let current = store.load(), let refreshToken = current.refreshToken else { throw CodexOAuthError.signInExpired }
        let send = self.send
        let store = self.store
        let now = self.now
        let task = Task<OAuthTokens, Error> {
            let (data, response) = try await send(CodexOAuth.refreshRequest(refreshToken: refreshToken))
            let status = CodexSignIn.status(response)
            if [400, 401, 403].contains(status) {
                store.clear()
                throw CodexOAuthError.signInExpired
            }
            guard (200..<300).contains(status) else { throw CodexOAuthError.rejected(status: status) }
            guard let tokens = CodexOAuth.parseTokens(data, previous: current, now: now()) else { throw CodexOAuthError.malformedResponse }
            if let before = CodexOAuth.accountID(current), let after = CodexOAuth.accountID(tokens), before != after {
                store.clear()
                throw CodexOAuthError.accountChanged
            }
            store.save(tokens)
            return tokens
        }
        refreshing = task
        defer { refreshing = nil }
        return try await task.value
    }

    /// The stored tokens, refreshed first when they have less than `CodexOAuth.refreshWindow` left.
    public func validTokens() async throws -> OAuthTokens {
        guard let tokens = store.load() else { throw CodexOAuthError.signInExpired }
        if tokens.expiresAt.timeIntervalSince(now()) > CodexOAuth.refreshWindow { return tokens }
        return try await refresh()
    }
}
