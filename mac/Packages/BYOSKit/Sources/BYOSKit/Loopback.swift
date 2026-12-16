import Foundation
import Network
import os

struct LoopbackRequest: Sendable {
    let method: String
    /// The request target as sent (path and query).
    let target: String
    let host: String?
}

struct LoopbackReply: Sendable {
    let status: Int
    let contentType: String
    let body: String
    var csp = "default-src 'none'; frame-ancestors 'none'"

    static func text(_ status: Int, _ body: String) -> LoopbackReply {
        LoopbackReply(status: status, contentType: "text/plain; charset=utf-8", body: body)
    }

    /// The page the browser shows once the app has the authorization code.
    static func returnPage(provider: String, app: String) -> LoopbackReply {
        let esc = { (s: String) in s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;") }
        let html = "<!doctype html><html><head><meta charset='utf-8'><meta name='viewport' content='width=device-width'>"
            + "<title>Signed in</title></head><body style='font-family:system-ui;padding:48px;text-align:center'>"
            + "<h2>Signed in to \(esc(provider))</h2><p>Authorization received. You can return to \(esc(app)).</p></body></html>"
        return LoopbackReply(status: 200, contentType: "text/html; charset=utf-8", body: html,
                             csp: "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'")
    }
}

/// A one-purpose HTTP/1.1 listener on the loopback interface for an OAuth redirect. Each connection gets one
/// request, one reply, then is closed.
final class LoopbackServer: @unchecked Sendable {
    /// Why a listener could not be bound. `inUse` is true only when another socket holds the address.
    struct BindFailed: Error, CustomStringConvertible {
        var reason = "unknown"
        var inUse = false
        var description: String { "BindFailed(\(inUse ? "address in use" : reason))" }
    }

    static let log = Logger(subsystem: "app.chesslens.etude.byos", category: "loopback")

    private static func failure(_ error: Error, host: String, port: UInt16, stage: String) -> BindFailed {
        var inUse = false
        if case .posix(let code)? = error as? NWError, code == .EADDRINUSE { inUse = true }
        let reason = "\(stage): \(error)"
        log.error("Loopback bind \(host, privacy: .public):\(port, privacy: .public) failed (\(reason, privacy: .public))")
        return BindFailed(reason: reason, inUse: inUse)
    }

    typealias Handler = @Sendable (LoopbackRequest) -> (reply: LoopbackReply, after: (@Sendable () -> Void)?)

    private let queue = DispatchQueue(label: "byos.loopback")
    private let handler: Handler
    private let listeners = Locked<[NWListener]>([])
    private let connections = Locked<[ObjectIdentifier: NWConnection]>([:])

    init(handler: @escaping Handler) { self.handler = handler }

    /// Binds `host:port` (port 0 picks one) and returns the bound port. Throws `BindFailed` when the address is taken.
    func listen(host: String, port: UInt16) async throws -> UInt16 {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = false
        // Not acceptLocalOnly: in the iOS Simulator it drops connections from the loopback itself. The listener is
        // bound to a loopback address, and accept() refuses any peer that is not one.
        let nwPort = NWEndpoint.Port(rawValue: port) ?? .any
        // The address and port go only in the required local endpoint. Passing the port to NWListener as well
        // makes it throw EINVAL for any fixed port (port 0 happened to work), which looked like a busy port.
        params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: nwPort)
        let listener: NWListener
        do { listener = try NWListener(using: params) } catch { throw Self.failure(error, host: host, port: port, stage: "create") }
        listener.newConnectionHandler = { [weak self] c in self?.accept(c) }
        let ready = OneShot<UInt16>()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.resolve(.success(listener.port?.rawValue ?? 0))
            case .failed(let e):
                ready.resolve(.failure(Self.failure(e, host: host, port: port, stage: "failed")))
                listener.cancel()
            case .waiting(let e):
                // A listener only waits when it cannot bind; it would not recover in time for a sign-in.
                ready.resolve(.failure(Self.failure(e, host: host, port: port, stage: "waiting")))
                listener.cancel()
            case .cancelled: ready.resolve(.failure(BindFailed(reason: "cancelled")))
            default: break
            }
        }
        listeners.withLock { $0.append(listener) }
        listener.start(queue: queue)
        do { return try await ready.value(onCancel: { CancellationError() }) } catch {
            listener.cancel()
            throw error
        }
    }

    /// Closes every listener and open connection.
    func stop() {
        for l in listeners.withLock({ l in defer { l = [] }; return l }) {
            l.newConnectionHandler = nil
            l.stateUpdateHandler = nil
            l.cancel()
        }
        for c in connections.withLock({ c in defer { c = [:] }; return Array(c.values) }) { c.cancel() }
    }

    static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let a): return a.isLoopback
        case .ipv6(let a): return a.isLoopback || a.asIPv4?.isLoopback == true
        default: return false
        }
    }

    private func accept(_ c: NWConnection) {
        guard Self.isLoopback(c.endpoint) else {
            Self.log.error("Loopback listener refused a connection from a non-loopback peer")
            c.cancel()
            return
        }
        connections.withLock { $0[ObjectIdentifier(c)] = c }
        c.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed: self?.connections.withLock { $0[ObjectIdentifier(c)] = nil }
            default: break
            }
        }
        c.start(queue: queue)
        receive(c, buffer: Data())
    }

    private func receive(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, complete, error in
            guard let self else { c.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                self.respond(c, head: buf[buf.startIndex..<end.lowerBound])
            } else if buf.count > 16 * 1024 || complete || error != nil {
                if buf.isEmpty { c.cancel() } else { self.send(c, .text(400, "Invalid callback."), after: nil) }
            } else {
                self.receive(c, buffer: buf)
            }
        }
    }

    private func respond(_ c: NWConnection, head: Data) {
        let text = String(decoding: head, as: UTF8.self)
        let lines = text.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else { send(c, .text(400, "Invalid callback."), after: nil); return }
        var host: String?
        for l in lines.dropFirst() {
            guard let colon = l.firstIndex(of: ":") else { continue }
            if l[..<colon].lowercased() == "host" {
                if host != nil { send(c, .text(400, "Invalid callback."), after: nil); return }
                host = JS.trim(String(l[l.index(after: colon)...]))
            }
        }
        let (reply, after) = handler(LoopbackRequest(method: String(parts[0]), target: String(parts[1]), host: host))
        send(c, reply, after: after)
    }

    private func send(_ c: NWConnection, _ r: LoopbackReply, after: (@Sendable () -> Void)?) {
        let body = Data(r.body.utf8)
        let reason = [200: "OK", 400: "Bad Request", 404: "Not Found"][r.status] ?? "Error"
        let head = "HTTP/1.1 \(r.status) \(reason)\r\nContent-Type: \(r.contentType)\r\nContent-Length: \(body.count)\r\n"
            + "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: \(r.csp)\r\nConnection: close\r\n\r\n"
        c.send(content: Data(head.utf8) + body, isComplete: true, completion: .contentProcessed { _ in
            c.cancel()
            after?()
        })
    }
}

/// Splits a request target into its path and query items (repeated names kept).
struct CallbackURL {
    let path: String
    let items: [(String, String)]

    init?(target: String) {
        guard target.hasPrefix("/"), target.utf16.count <= 8192 else { return nil }
        let pieces = target.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let noFrag = String(pieces[0])
        let q = noFrag.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        // Kept percent-encoded, as WHATWG URL's pathname is.
        path = String(q[0])
        items = q.count > 1 ? Form.decode(String(q[1])) : []
    }

    func all(_ name: String) -> [String] { items.filter { $0.0 == name }.map(\.1) }
    func first(_ name: String) -> String? { items.first { $0.0 == name }?.1 }
    func has(_ name: String) -> Bool { items.contains { $0.0 == name } }
}
