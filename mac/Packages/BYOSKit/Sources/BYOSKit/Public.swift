import Foundation

/// A model a provider offers, as the picker shows it.
public struct BYOSModel: Sendable, Equatable, Hashable {
    public let id: String
    public let name: String
    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// A provider's sign-in state plus its live model list (cached for 60 s).
public struct BYOSStatus: Sendable, Equatable {
    public var ready: Bool
    public var account: String?
    public var models: [BYOSModel]
    /// An error code when the model list failed (`reconnect-required` also makes `ready` false).
    public var error: String?
    /// Claude's paste-code sign-in is waiting for `submitCode`.
    public var awaitingCode: Bool

    public init(ready: Bool, account: String? = nil, models: [BYOSModel] = [], error: String? = nil, awaitingCode: Bool = false) {
        self.ready = ready
        self.account = account
        self.models = models
        self.error = error
        self.awaitingCode = awaitingCode
    }
}

/// Static metadata for one provider.
public struct BYOSProviderInfo: Sendable, Equatable {
    public let id: String
    public let name: String
    /// "oauth", "apiKey" or "both".
    public let authKind: String
    public let setupText: String
    public let setupURL: String
    /// "loopback", "loopback+paste", "device" or "".
    public let flow: String

    public init(id: String, name: String, authKind: String, setupText: String, setupURL: String, flow: String) {
        self.id = id
        self.name = name
        self.authKind = authKind
        self.setupText = setupText
        self.setupURL = setupURL
        self.flow = flow
    }
}

/// Every error the hub throws. `message` is always safe to show: it never contains a key, a token or a raw
/// provider payload (provider text is redacted, whitespace-collapsed and capped at 200 characters).
///
/// Codes: reconnect-required, consent-required, quota, unavailable, auth-failed, bad-request, canceled, busy,
/// storage-unavailable, unsupported, invalid-response.
public struct BYOSError: Error, LocalizedError, Sendable, Equatable {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    public var errorDescription: String? { message }

    public static let canceled = BYOSError(code: "canceled", message: "Canceled.")
    static func badRequest(_ message: String) -> BYOSError { BYOSError(code: "bad-request", message: message) }
    static let opaque = BYOSError(code: "unavailable", message: "The operation could not be completed.")
}

/// Where secrets live: one JSON record per provider. Implementations must replace a record atomically.
public protocol BYOSSecretStore: Sendable {
    func get(_ key: String) async throws -> String?
    func set(_ key: String, _ value: String) async throws
    func delete(_ key: String) async throws
}

public struct BYOSConfiguration: Sendable {
    public var secretStore: any BYOSSecretStore
    /// All provider traffic goes through this session (inject one with a URLProtocol stub in tests).
    public var urlSession: URLSession
    /// Shown in OpenRouter's usage dashboard and on the sign-in callback page.
    public var appTitle: String
    /// OpenRouter's HTTP-Referer attribution.
    public var referer: String
    public var now: @Sendable () -> Date

    // Test hooks.
    var sleep: @Sendable (Double) async throws -> Void = { seconds in try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1e9)) }
    /// Claude's OAuth client only accepts http://localhost:54134/callback.
    var claudeLoopbackPort: UInt16 = 54134
    var signInTimeout: Double = 5 * 60

    public init(secretStore: any BYOSSecretStore = KeychainSecretStore(),
                urlSession: URLSession = BYOSConfiguration.defaultSession(),
                appTitle: String = "Étude",
                referer: String = "https://github.com/gm2211/etude",
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.secretStore = secretStore
        self.urlSession = urlSession
        self.appTitle = appTitle
        self.referer = referer
        self.now = now
    }

    /// An ephemeral session that never stores or sends cookies and keeps no cache.
    public static func defaultSession() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieAcceptPolicy = .never
        c.httpShouldSetCookies = false
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }

    var nowMs: @Sendable () -> Double {
        let now = self.now
        return { now().timeIntervalSince1970 * 1000 }
    }
}
