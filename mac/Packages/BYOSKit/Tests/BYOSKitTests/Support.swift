import CryptoKit
import Foundation
import Security
import Testing
@testable import BYOSKit

/// Every test runs inside this serialized suite: the URLProtocol stub is process-global.
@Suite(.serialized) struct BYOS {}

// MARK: URLProtocol stub

struct Recorded: Sendable {
    let url: URL
    let method: String
    let headers: [String: String]
    let body: Data

    var path: String { url.path }
    var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
    var form: [String: String] { Dictionary(Form.decode(String(decoding: body, as: UTF8.self)), uniquingKeysWith: { a, _ in a }) }
    var formPairs: [(String, String)] { Form.decode(String(decoding: body, as: UTF8.self)) }
    func header(_ name: String) -> String? { headers.first { $0.key.lowercased() == name.lowercased() }?.value }
}

struct StubResponse: Sendable {
    var status: Int = 200
    var headers: [String: String] = [:]
    var chunks: [Data] = []
    /// Keep the response open after the chunks until the request is cancelled.
    var hang = false

    static func json(_ object: Any, status: Int = 200) -> StubResponse {
        StubResponse(status: status, headers: ["Content-Type": "application/json"], chunks: [JS.data(object)])
    }

    static func text(_ s: String, status: Int = 200, chunkSize: Int? = nil) -> StubResponse {
        let bytes = Array(s.utf8)
        guard let n = chunkSize else { return StubResponse(status: status, headers: ["Content-Type": "text/event-stream"], chunks: [Data(bytes)]) }
        let chunks = stride(from: 0, to: bytes.count, by: n).map { Data(bytes[$0..<min($0 + n, bytes.count)]) }
        return StubResponse(status: status, headers: ["Content-Type": "text/event-stream"], chunks: chunks)
    }
}

typealias StubHandler = @Sendable (Recorded) async throws -> StubResponse

final class Stub: @unchecked Sendable {
    static let current = Locked<Stub?>(nil)
    let handler: StubHandler
    let calls = Locked<[Recorded]>([])
    let stopped = Locked(0)

    init(_ handler: @escaping StubHandler) {
        self.handler = handler
        Stub.current.withLock { $0 = self }
    }

    var session: URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: c)
    }

    var recorded: [Recorded] { calls.current }
    func requests(_ pathSuffix: String) -> [Recorded] { recorded.filter { $0.url.absoluteString.hasSuffix(pathSuffix) || $0.path.hasSuffix(pathSuffix) } }
}

final class StubProtocol: URLProtocol, @unchecked Sendable {
    private struct Box: @unchecked Sendable {
        let proto: URLProtocol
        let client: (any URLProtocolClient)?
    }
    private var work: Task<Void, Never>?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private static func body(_ r: URLRequest) -> Data {
        if let b = r.httpBody { return b }
        guard let s = r.httpBodyStream else { return Data() }
        s.open()
        defer { s.close() }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while s.hasBytesAvailable {
            let n = s.read(&buf, maxLength: buf.count)
            if n <= 0 { break }
            out.append(buf, count: n)
        }
        return out
    }

    override func startLoading() {
        guard let stub = Stub.current.current else { return }
        let r = request
        let rec = Recorded(url: r.url!, method: r.httpMethod ?? "GET", headers: r.allHTTPHeaderFields ?? [:], body: Self.body(r))
        stub.calls.withLock { $0.append(rec) }
        let box = Box(proto: self, client: client)
        work = Task {
            let client = box.client, me = box.proto
            do {
                let res = try await stub.handler(rec)
                let http = HTTPURLResponse(url: rec.url, statusCode: res.status, httpVersion: "HTTP/1.1", headerFields: res.headers)!
                client?.urlProtocol(me, didReceive: http, cacheStoragePolicy: .notAllowed)
                for chunk in res.chunks {
                    if Task.isCancelled { return }
                    client?.urlProtocol(me, didLoad: chunk)
                    if res.chunks.count > 1 { await Task.yield() }
                }
                if res.hang {
                    while !Task.isCancelled { try? await Task.sleep(nanoseconds: 5_000_000) }
                    return
                }
                client?.urlProtocolDidFinishLoading(me)
            } catch {
                client?.urlProtocol(me, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {
        work?.cancel()
        Stub.current.current?.stopped.withLock { $0 += 1 }
    }
}

// MARK: Clock and configuration

final class Clock: @unchecked Sendable {
    let ms: Locked<Double>
    init(_ ms: Double = 1_000_000) { self.ms = Locked(ms) }
    func advance(_ by: Double) { ms.withLock { $0 += by } }
    var now: @Sendable () -> Date { { [ms] in Date(timeIntervalSince1970: ms.current / 1000) } }
    var nowMs: @Sendable () -> Double { { [ms] in ms.current } }
}

func config(_ stub: Stub, store: InMemorySecretStore = InMemorySecretStore(), clock: Clock = Clock(),
            sleep: (@Sendable (Double) async throws -> Void)? = nil) -> BYOSConfiguration {
    var c = BYOSConfiguration(secretStore: store, urlSession: stub.session, appTitle: "Étude", referer: "https://github.com/gm2211/etude", now: clock.now)
    if let sleep { c.sleep = sleep }
    c.claudeLoopbackPort = 0
    c.signInTimeout = 20
    return c
}

func http(_ stub: Stub) -> HTTP { HTTP(session: stub.session) }

func sse(_ events: [Any]) -> String {
    events.map { e in
        if let s = e as? String { return s }
        return "data: \(String(decoding: JS.data(e), as: UTF8.self))\r\n\r\n"
    }.joined()
}

/// A real GET against the loopback listener (not through the stub).
func realGET(_ url: String) async throws -> (Int, String) {
    let s = URLSession(configuration: .ephemeral)
    defer { s.invalidateAndCancel() }
    let (data, response) = try await s.data(from: URL(string: url)!)
    return ((response as! HTTPURLResponse).statusCode, String(decoding: data, as: UTF8.self))
}

/// Query items decoded as a form (`+` is a space, as URLSearchParams writes it).
func query(_ url: String) -> [String: String] {
    Dictionary(queryItems(url), uniquingKeysWith: { a, _ in a })
}

func queryItems(_ url: String) -> [(String, String)] {
    let q = url.split(separator: "?", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
    return Form.decode(q)
}

func waitUntil(_ timeout: Double = 5, _ condition: @Sendable () -> Bool) async throws {
    let start = Date()
    while !condition() {
        if Date().timeIntervalSince(start) > timeout { throw CancellationError() }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
}

func expectError<T>(_ code: String, _ body: () async throws -> T, sourceLocation: SourceLocation = #_sourceLocation) async {
    do {
        _ = try await body()
        Issue.record("expected \(code), got success", sourceLocation: sourceLocation)
    } catch let e as BYOSError {
        #expect(e.code == code, "message: \(e.message)", sourceLocation: sourceLocation)
    } catch let e as any FixedTextError {
        #expect(e.code == code, sourceLocation: sourceLocation)
    } catch {
        Issue.record("expected \(code), got \(error)", sourceLocation: sourceLocation)
    }
}

// MARK: JWT signing

struct ES256Signer {
    let key = P256.Signing.PrivateKey()
    let kid: String

    var jwk: [String: Any] {
        let raw = key.publicKey.rawRepresentation
        return ["kty": "EC", "crv": "P-256", "x": raw.prefix(32).base64URL, "y": raw.suffix(32).base64URL, "kid": kid, "alg": "ES256"]
    }

    func sign(_ claims: [String: Any], kid overrideKid: String? = nil) -> String {
        let header = JS.data(["alg": "ES256", "kid": overrideKid ?? kid]).base64URL
        let payload = JS.data(claims).base64URL
        let sig = try! key.signature(for: Data("\(header).\(payload)".utf8)).rawRepresentation
        return "\(header).\(payload).\(sig.base64URL)"
    }
}

struct RS256Signer {
    let key: SecKey
    let kid: String
    let n: Data, e: Data

    init?(kid: String) {
        let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
                                    kSecAttrKeySizeInBits as String: 2048]
        guard let raw = Data(base64Encoded: testRSAPrivateKeyBase64, options: .ignoreUnknownCharacters),
              let k = SecKeyCreateWithData(raw as CFData, attrs as CFDictionary, nil), let pub = SecKeyCopyPublicKey(k),
              let der = SecKeyCopyExternalRepresentation(pub, nil) as Data?, let (n, e) = Self.parsePKCS1(der) else { return nil }
        key = k
        self.kid = kid
        self.n = n
        self.e = e
    }

    var jwk: [String: Any] { ["kty": "RSA", "n": n.base64URL, "e": e.base64URL, "kid": kid, "alg": "RS256", "use": "sig"] }

    func sign(_ claims: [String: Any], kid overrideKid: String? = nil, corrupt: Bool = false) -> String {
        let header = JS.data(["alg": "RS256", "kid": overrideKid ?? kid]).base64URL
        let payload = JS.data(claims).base64URL
        var sig = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data("\(header).\(payload)".utf8) as CFData, nil)! as Data
        if corrupt { sig[sig.startIndex] ^= 1 }
        return "\(header).\(payload).\(sig.base64URL)"
    }

    /// RSAPublicKey ::= SEQUENCE { modulus INTEGER, publicExponent INTEGER }
    static func parsePKCS1(_ d: Data) -> (Data, Data)? {
        var i = d.startIndex
        func len() -> Int? {
            guard i < d.endIndex else { return nil }
            let b = d[i]; i += 1
            if b < 0x80 { return Int(b) }
            var n = 0
            for _ in 0..<Int(b & 0x7F) { guard i < d.endIndex else { return nil }; n = n << 8 | Int(d[i]); i += 1 }
            return n
        }
        guard d[i] == 0x30 else { return nil }
        i += 1
        _ = len()
        func int() -> Data? {
            guard i < d.endIndex, d[i] == 0x02 else { return nil }
            i += 1
            guard let l = len() else { return nil }
            let v = d[i..<i + l]
            i += l
            return Data(v.drop(while: { $0 == 0 }))
        }
        guard let n = int(), let e = int() else { return nil }
        return (n, e)
    }
}
