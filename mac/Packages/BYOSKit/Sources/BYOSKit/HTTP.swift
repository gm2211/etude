import Foundation

struct HTTPResult: Sendable {
    let status: Int
    let body: Data
    var ok: Bool { (200..<300).contains(status) }
    var json: Any? { JS.parse(body) }
}

/// Refuses every redirect (fetch's `redirect: 'error'`): a credential-bearing request never follows one.
final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// An open streaming response.
struct HTTPStream {
    let status: Int
    let bytes: URLSession.AsyncBytes
    var ok: Bool { (200..<300).contains(status) }

    /// The whole (error) body, capped.
    func readAll(max: Int = 2 << 20) async throws -> Data {
        var out = Data()
        do {
            for try await b in bytes {
                out.append(b)
                if out.count > max { throw TransportError.tooLarge }
            }
        } catch let e as TransportError { throw e } catch { throw HTTP.normalize(error) }
        return out
    }
}

struct HTTP: Sendable {
    let session: URLSession

    static func request(_ url: String, method: String = "GET", headers: [String: String] = [:], body: Data? = nil,
                        timeout: Double = 30) -> URLRequest {
        var r = URLRequest(url: URL(string: url)!)
        r.httpMethod = method
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        r.httpBody = body
        r.timeoutInterval = timeout
        r.httpShouldHandleCookies = false
        r.cachePolicy = .reloadIgnoringLocalCacheData
        return r
    }

    /// Cancellation stays CancellationError; every other transport failure is `TransportError.network`.
    static func normalize(_ error: Error) -> Error {
        if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { return CancellationError() }
        if let e = error as? TransportError { return e }
        return TransportError.network
    }

    func send(_ request: URLRequest, maxBody: Int = 8 << 20) async throws -> HTTPResult {
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request, delegate: NoRedirect()) } catch { throw Self.normalize(error) }
        guard let http = response as? HTTPURLResponse else { throw TransportError.network }
        if (300..<400).contains(http.statusCode) { throw TransportError.redirect }
        if data.count > maxBody { throw TransportError.tooLarge }
        return HTTPResult(status: http.statusCode, body: data)
    }

    func open(_ request: URLRequest) async throws -> HTTPStream {
        let bytes: URLSession.AsyncBytes, response: URLResponse
        do { (bytes, response) = try await session.bytes(for: request, delegate: NoRedirect()) } catch { throw Self.normalize(error) }
        guard let http = response as? HTTPURLResponse else { throw TransportError.network }
        if (300..<400).contains(http.statusCode) {
            bytes.task.cancel()
            throw TransportError.redirect
        }
        return HTTPStream(status: http.statusCode, bytes: bytes)
    }
}
