import CryptoKit
import Foundation

/// A value behind a lock.
final class Locked<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()
    init(_ value: Value) { self.value = value }
    @discardableResult
    func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
    var current: Value { withLock { $0 } }
}

// MARK: JSON values as JavaScript sees them

enum JS {
    static func parse(_ data: Data) -> Any? {
        try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    /// Stable key order, so an unchanged record serializes to the same bytes.
    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }

    static func data(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes, .fragmentsAllowed, .sortedKeys])) ?? Data()
    }

    static func record(_ x: Any?) -> [String: Any]? { x as? [String: Any] }
    static func array(_ x: Any?) -> [Any]? { x as? [Any] }

    static func isBool(_ x: Any?) -> Bool {
        guard let n = x as? NSNumber else { return false }
        return CFGetTypeID(n) == CFBooleanGetTypeID()
    }

    /// `typeof x === 'number'` (booleans excluded), finite or not.
    static func number(_ x: Any?) -> Double? {
        guard let n = x as? NSNumber, !isBool(n), !(x is String) else { return nil }
        return n.doubleValue
    }

    static func finite(_ x: Any?) -> Double? {
        guard let d = number(x), d.isFinite else { return nil }
        return d
    }

    static func bool(_ x: Any?) -> Bool? {
        guard isBool(x), let n = x as? NSNumber else { return nil }
        return n.boolValue
    }

    static func string(_ x: Any?) -> String? { x as? String }

    static func hasControl(_ s: String) -> Bool { s.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F } }
    static func hasWhitespace(_ s: String) -> Bool { s.unicodeScalars.contains { $0.properties.isWhitespace } }

    /// A non-empty string of at most `max` UTF-16 units with no control characters.
    static func text(_ x: Any?, max: Int = 32_768) -> String? {
        guard let s = x as? String, !s.isEmpty, s.utf16.count <= max, !hasControl(s) else { return nil }
        return s
    }

    /// JavaScript truthiness.
    static func truthy(_ x: Any?) -> Bool {
        guard let x, !(x is NSNull) else { return false }
        if let b = bool(x) { return b }
        if let d = number(x) { return d != 0 && !d.isNaN }
        if let s = x as? String { return !s.isEmpty }
        return true
    }

    /// `value ?? fallback` where JSON null and absent both count as nullish.
    static func present(_ x: Any?) -> Any? {
        guard let x, !(x is NSNull) else { return nil }
        return x
    }

    static func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Collapses runs of whitespace to one space (JS `replace(/\s+/g, ' ')`).
    static func collapseWhitespace(_ s: String) -> String {
        var out = ""
        var inSpace = false
        for ch in s {
            if ch.unicodeScalars.allSatisfy({ $0.properties.isWhitespace }) {
                if !inSpace { out.append(" ") }
                inSpace = true
            } else {
                out.append(ch)
                inSpace = false
            }
        }
        return out
    }

    /// The first `n` UTF-16 units, never splitting a surrogate pair.
    static func prefixUTF16(_ s: String, _ n: Int) -> String {
        if s.utf16.count <= n { return s }
        var out = ""
        var used = 0
        for ch in s {
            let c = String(ch).utf16.count
            if used + c > n { break }
            out.append(ch)
            used += c
        }
        return out
    }
}

// MARK: Encodings

enum Form {
    private static let unreserved: Set<UInt8> = Set(Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789*-._".utf8))

    /// application/x-www-form-urlencoded exactly as URLSearchParams serializes it.
    static func encodeComponent(_ s: String) -> String {
        var out = ""
        for b in s.utf8 {
            if unreserved.contains(b) { out.append(Character(UnicodeScalar(b))) }
            else if b == 0x20 { out.append("+") }
            else { out.append(String(format: "%%%02X", b)) }
        }
        return out
    }

    static func encode(_ pairs: [(String, String)]) -> String {
        pairs.map { "\(encodeComponent($0.0))=\(encodeComponent($0.1))" }.joined(separator: "&")
    }

    static func decode(_ s: String) -> [(String, String)] {
        s.split(separator: "&", omittingEmptySubsequences: true).map { part in
            let kv = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            func dec(_ x: Substring) -> String {
                (String(x).replacingOccurrences(of: "+", with: " ").removingPercentEncoding) ?? String(x)
            }
            return (dec(kv[0]), kv.count > 1 ? dec(kv[1]) : "")
        }
    }

    /// A query string built with URLSearchParams semantics, in the given order.
    static func url(_ base: String, _ pairs: [(String, String)]) -> String {
        pairs.isEmpty ? base : "\(base)?\(encode(pairs))"
    }
}

extension Data {
    init?(base64URL: String) {
        var s = base64URL.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            .replacingOccurrences(of: "=", with: "")
        while s.count % 4 != 0 { s.append("=") }
        self.init(base64Encoded: s)
    }

    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

enum Crypto {
    static func randomBytes(_ n: Int) -> Data {
        var g = SystemRandomNumberGenerator()
        return Data((0..<n).map { _ in UInt8.random(in: .min ... .max, using: &g) })
    }

    static func randomBase64URL(_ n: Int) -> String { randomBytes(n).base64URL }

    /// PKCE S256: base64url(sha256(ascii(verifier))).
    static func s256(_ verifier: String) -> String { Data(SHA256.hash(data: Data(verifier.utf8))).base64URL }

    static func equal(_ a: String?, _ b: String) -> Bool {
        guard let a else { return false }
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count, !x.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }

    static func uuid() -> String { UUID().uuidString.lowercased() }
}

// MARK: Concurrency

/// A FIFO async mutex. Waiting is cancelable (throws CancellationError); the holder is not interrupted.
actor AsyncLock {
    private var held = false
    private var waiters: [(id: UUID, cont: CheckedContinuation<Void, Error>)] = []

    func acquire() async throws {
        if !held {
            held = true
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { c.resume(throwing: CancellationError()) } else { waiters.append((id, c)) }
            }
        } onCancel: {
            Task { await self.drop(id) }
        }
    }

    func release() {
        if waiters.isEmpty { held = false } else { waiters.removeFirst().cont.resume() }
    }

    private func drop(_ id: UUID) {
        if let i = waiters.firstIndex(where: { $0.id == id }) { waiters.remove(at: i).cont.resume(throwing: CancellationError()) }
    }

    nonisolated func run<T>(_ body: () async throws -> T) async throws -> T {
        try await acquire()
        do {
            let value = try await body()
            await release()
            return value
        } catch {
            await release()
            throw error
        }
    }
}

/// A value set once; waiters resume when it is.
final class OneShot<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, Error>?
    private var waiters: [CheckedContinuation<T, Error>] = []

    @discardableResult
    func resolve(_ r: Result<T, Error>) -> Bool {
        lock.lock()
        guard result == nil else { lock.unlock(); return false }
        result = r
        let w = waiters
        waiters = []
        lock.unlock()
        for c in w { c.resume(with: r) }
        return true
    }

    var isResolved: Bool { lock.lock(); defer { lock.unlock() }; return result != nil }

    /// Waits; task cancellation resolves the value with `onCancel`.
    func value(onCancel: @escaping @Sendable () -> Error) async throws -> T {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in
                lock.lock()
                if let r = result { lock.unlock(); c.resume(with: r); return }
                waiters.append(c)
                lock.unlock()
            }
        } onCancel: {
            self.resolve(.failure(onCancel()))
        }
    }
}

/// In-flight operations per account, so a sign-out or account switch can cancel them.
final class OpRegistry: Sendable {
    private let entries = Locked<[UUID: (account: String?, cancel: @Sendable () -> Void)]>([:])

    /// Runs `body` as its own task; cancelling the caller cancels it, and so does `stop`/`stopAll`.
    func run<T: Sendable>(account: String?, id: UUID = UUID(), _ body: @escaping @Sendable () async throws -> T) async throws -> T {
        let task = Task { try await body() }
        entries.withLock { $0[id] = (account, { task.cancel() }) }
        defer { entries.withLock { $0[id] = nil } }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    func stop(account: String?, except: UUID? = nil) {
        guard let account else { return }
        let hit = entries.withLock { e in e.filter { $0.value.account == account && $0.key != except }.map(\.value.cancel) }
        hit.forEach { $0() }
    }

    func stopAll() {
        entries.withLock { e in e.values.map(\.cancel) }.forEach { $0() }
    }
}

// MARK: Internal errors

/// A client error whose message is fixed text (never anything a provider said).
protocol FixedTextError: Error, Sendable {
    var code: String { get }
    var status: Int? { get }
    var message: String { get }
    init(_ code: String, _ status: Int?)
}

extension FixedTextError {
    static func canceled() -> Self { Self("canceled", nil) }
    static func checkCancel() throws { if Task.isCancelled { throw Self("canceled", nil) } }

    /// TS `guarded`: cancellation wins, the client's own errors pass, anything else is `unavailable`.
    static func guarded<T>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch {
            if Task.isCancelled { throw Self("canceled", nil) }
            if let e = error as? Self { throw e }
            if error is CancellationError { throw Self("canceled", nil) }
            throw Self("unavailable", nil)
        }
    }
}

/// An error that already carries a code and safe text (ChatGPT and Claude clients, the hub).
protocol SafeError: FixedTextError {}

/// A provider's refusal with its HTTP status. The message never includes the credential.
struct ProviderRequestError: Error, Sendable {
    let message: String
    let status: Int
    /// OpenRouter's 401/403 on its model list (TS OpenRouterAuthenticationError).
    var openRouterAuth = false
}

/// A provider error after output was already streamed: never retried.
struct StreamedError: Error, Sendable { let cause: Error }

enum TransportError: Error, Sendable { case network, redirect, tooLarge }
