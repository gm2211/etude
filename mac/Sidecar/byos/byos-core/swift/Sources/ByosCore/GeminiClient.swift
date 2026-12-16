import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Talks to Gemini (Google AI) with the person's own API key: no CLI, no Mac and no server in between.
/// The key goes only in the `x-goog-api-key` header and only to `generativelanguage.googleapis.com`;
/// an HTTP redirect is refused, since URLSession would otherwise send that header on to another host.
/// Request shapes, messages and stream rules live in `GeminiAPI` and run the same vectors as the
/// TypeScript adapter.
///
/// Keep the key in a `KeychainTokenStore` (see `GeminiClient.init(store:)`). Billing goes to the key's
/// Google Cloud project. No authenticated call to Google has been made by the tests: they use a
/// URLProtocol stub.
public struct GeminiClient: Sendable {
    private let apiKey: @Sendable () throws -> String
    private let session: URLSession
    private let cooldowns: BusyCooldowns

    /// `apiKey` is read for every request, so a key the person changes in Settings applies at once.
    /// Throw, or return an empty string, when there is none.
    public init(
        apiKey: @escaping @Sendable () throws -> String,
        session: URLSession = .shared,
        cooldowns: BusyCooldowns = .shared
    ) {
        self.apiKey = apiKey
        self.session = session
        self.cooldowns = cooldowns
    }

    public init(apiKey: String, session: URLSession = .shared, cooldowns: BusyCooldowns = .shared) {
        self.init(apiKey: { apiKey }, session: session, cooldowns: cooldowns)
    }

    /// Reads the key from a token store where it was saved with `GeminiClient.tokens(forKey:)`, such as
    /// `KeychainTokenStore(service: "com.example.gemini")`.
    public init(store: TokenStore, session: URLSession = .shared, cooldowns: BusyCooldowns = .shared) {
        self.init(apiKey: { store.load()?.accessToken ?? "" }, session: session, cooldowns: cooldowns)
    }

    /// A plain API key as the token a `TokenStore` keeps: the key is the access token, and it never
    /// expires. `store.save(GeminiClient.tokens(forKey: pasted))`.
    public static func tokens(forKey key: String) -> OAuthTokens {
        OAuthTokens(accessToken: key.trimmingCharacters(in: .whitespacesAndNewlines), expiresAt: .distantFuture)
    }

    // MARK: Calls

    /// The chat-capable models, newest first (up to `GeminiAPI.maxModelPages` pages).
    public func models() async throws -> [GeminiAPI.Model] {
        var models: [GeminiAPI.Model] = []
        var seen = Set<String>()
        var pageToken: String?
        for _ in 0..<GeminiAPI.maxModelPages {
            let (data, _) = try await perform(try request(GeminiAPI.modelsURL(pageToken: pageToken), body: nil), lane: .foreground)
            let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            models += GeminiAPI.parseModels(payload?["models"], seen: &seen)
            guard let next = payload?["nextPageToken"] as? String, !next.isEmpty else { break }
            pageToken = next
        }
        return GeminiAPI.sortModels(models)
    }

    /// Streams an answer. The stream ends with `.done`, or throws a `GeminiError` (bad key, refusal,
    /// empty answer, busy provider) or the connection's own error. Cancelling the task that reads it,
    /// or dropping the stream, cancels the request.
    public func stream(
        model: String,
        turns: [GeminiAPI.Turn],
        webSearch: Bool = false,
        effort: String? = nil,
        lane: RequestLane = .foreground
    ) -> AsyncThrowingStream<GeminiEvent, Error> {
        AsyncThrowingStream { continuation in
            let box = CallBox()
            let task = Task {
                do {
                    try await withTaskCancellationHandler {
                        let url = try GeminiAPI.chatURL(model: model)
                        let body = GeminiAPI.chatBody(turns: turns, webSearch: webSearch, effort: effort)
                        let request = try self.request(url, body: body)
                        _ = try await self.perform(request, lane: lane, keeping: box)
                        guard let call = box.call else { throw GeminiError(status: 200, message: ProviderErrors.emptyResponse(GeminiAPI.provider)) }
                        var lines = SSELineBuffer()
                        var reader = GeminiAPI.StreamReader(key: try self.key())
                        for try await chunk in call.body {
                            for line in lines.append(chunk) {
                                for event in try reader.consume(line) { continuation.yield(event) }
                            }
                        }
                        for line in lines.finish() {
                            for event in try reader.consume(line) { continuation.yield(event) }
                        }
                        for event in try reader.finish() { continuation.yield(event) }
                    } onCancel: {
                        box.cancel()
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: Self.tidy(error))
                }
            }
            continuation.onTermination = { _ in
                box.cancel()
                task.cancel()
            }
        }
    }

    /// Makes `n` images (1 to 4, one request each) with an image model; the default is
    /// `GeminiAPI.defaultImageModel`. `aspectRatio` such as "1:1", "16:9" or "2:3".
    public func images(prompt: String, n: Int = 1, model: String? = nil, aspectRatio: String? = nil) async throws -> [GeminiAPI.Image] {
        guard n >= 1, n <= 4 else { throw GeminiError(status: 400, message: "n must be 1 to 4.") }
        let body = try GeminiAPI.imageBody(prompt: prompt, aspectRatio: aspectRatio)
        let url = try GeminiAPI.imageURL(model: model)
        var images: [GeminiAPI.Image] = []
        for _ in 0..<n {
            let (data, _) = try await perform(try request(url, body: body), lane: .foreground)
            guard let image = GeminiAPI.finalImage(in: try? JSONSerialization.jsonObject(with: data)) else {
                throw GeminiError(status: 502, message: "Gemini answered without an image. Try a different prompt.")
            }
            images.append(image)
        }
        return images
    }

    // MARK: Plumbing

    /// The key for this request, trimmed; throws a 401 `GeminiError` when there is none.
    private func key() throws -> String {
        let key = ((try? apiKey()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw GeminiError(status: 401, message: GeminiAPI.missingKeyMessage) }
        return key
    }

    private func request(_ url: URL, body: [String: Any]?) throws -> URLRequest {
        var request = URLRequest(url: url)
        // The default gives up after 60 silent seconds; a picture or a long think can take longer.
        request.timeoutInterval = 300
        request.setValue(try key(), forHTTPHeaderField: "x-goog-api-key")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "content-type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return request
    }

    /// Sends `request` through the busy rules. A success returns the whole body, or, with `keeping`,
    /// leaves the open call in the box for streaming. Every failure becomes a `GeminiError` whose
    /// message holds neither the key nor the provider's raw body.
    @discardableResult
    private func perform(_ request: URLRequest, lane: RequestLane, keeping box: CallBox? = nil) async throws -> (Data, HTTPURLResponse) {
        let key = try key()
        let session = session
        let result: (Data, URLResponse)
        do {
            result = try await sendRetryingWhenBusy(provider: GeminiAPI.provider, lane: lane, cooldowns: cooldowns) {
                let call = GeminiCall(request: request, session: session)
                let response = try await call.response()
                guard let http = response as? HTTPURLResponse else {
                    call.cancel()
                    throw GeminiError(status: 502, message: "Gemini sent an unreadable answer. Try again.")
                }
                if call.wasRedirected, (300..<400).contains(http.statusCode) {
                    call.cancel()
                    throw GeminiError(status: http.statusCode, message: GeminiAPI.redirectMessage)
                }
                if let box, (200..<300).contains(http.statusCode) {
                    box.set(call)
                    return (Data(), response)
                }
                return (try await call.drain(), response)
            }
        } catch let busy as ProviderBusyError {
            throw GeminiError(status: 429, message: GeminiAPI.redact(busy.message, key: key))
        } catch {
            throw Self.tidy(error)
        }
        guard let http = result.1 as? HTTPURLResponse else {
            throw GeminiError(status: 502, message: "Gemini sent an unreadable answer. Try again.")
        }
        guard (200..<300).contains(http.statusCode) else {
            let safeBody = Data(GeminiAPI.redact(String(decoding: result.0, as: UTF8.self), key: key).utf8)
            let status = GeminiAPI.status(for: http.statusCode, body: safeBody)
            var headers: [String: String] = [:]
            for (name, value) in http.allHeaderFields {
                if let name = name as? String, let value = value as? String { headers[name] = value }
            }
            let message = ProviderErrors.message(GeminiAPI.provider, status: status, body: safeBody, headers: headers)
            throw GeminiError(status: status, message: GeminiAPI.redact(message, key: key))
        }
        return (result.0, http)
    }

    /// A cancelled connection is a cancellation, not a network failure.
    private static func tidy(_ error: Error) -> Error {
        if (error as? URLError)?.code == .cancelled { return CancellationError() }
        return error
    }
}

/// Holds the open response of a streaming request between the busy rules and the reader.
final class CallBox: @unchecked Sendable {
    private let lock = NSLock()
    private var held: GeminiCall?
    private var cancelled = false

    var call: GeminiCall? { lock.lock(); defer { lock.unlock() }; return held }

    func set(_ call: GeminiCall) {
        lock.lock()
        held = call
        let alreadyCancelled = cancelled
        lock.unlock()
        if alreadyCancelled { call.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let call = held
        lock.unlock()
        call?.cancel()
    }
}

/// One request on its own task delegate: refuses every redirect, and hands the answer back as a head
/// (`response()`) and a stream of body chunks, so a failure can be read whole and a success streamed.
final class GeminiCall: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let body: AsyncThrowingStream<Data, Error>
    private let bodyContinuation: AsyncThrowingStream<Data, Error>.Continuation
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var head: Result<URLResponse, Error>?
    private var waiter: CheckedContinuation<URLResponse, Error>?
    private var redirected = false

    init(request: URLRequest, session: URLSession) {
        var continuation: AsyncThrowingStream<Data, Error>.Continuation!
        body = AsyncThrowingStream(Data.self) { continuation = $0 }
        bodyContinuation = continuation
        super.init()
        let task = session.dataTask(with: request)
        task.delegate = self
        lock.lock()
        self.task = task
        lock.unlock()
        task.resume()
    }

    var wasRedirected: Bool { lock.lock(); defer { lock.unlock() }; return redirected }

    func cancel() {
        lock.lock()
        let task = task
        lock.unlock()
        task?.cancel()
    }

    /// The response head, once it arrives. Cancelling the waiting task cancels the request.
    func response() async throws -> URLResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URLResponse, Error>) in
                lock.lock()
                if let head {
                    lock.unlock()
                    continuation.resume(with: head)
                } else {
                    waiter = continuation
                    lock.unlock()
                }
            }
        } onCancel: {
            cancel()
        }
    }

    /// The whole body; for a failure answer, which is short.
    func drain() async throws -> Data {
        try await withTaskCancellationHandler {
            var data = Data()
            for try await chunk in body { data.append(chunk) }
            return data
        } onCancel: {
            cancel()
        }
    }

    private func setHead(_ result: Result<URLResponse, Error>) {
        lock.lock()
        guard head == nil else { lock.unlock(); return }
        head = result
        let waiting = waiter
        waiter = nil
        lock.unlock()
        waiting?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.lock()
        redirected = true
        lock.unlock()
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        setHead(.success(response))
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        bodyContinuation.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            setHead(.failure(error))
            bodyContinuation.finish(throwing: error)
        } else {
            lock.lock()
            let sawRedirect = redirected
            lock.unlock()
            // A redirect with no answer after it still must not read as success.
            setHead(.failure(sawRedirect ? GeminiError(status: 302, message: GeminiAPI.redirectMessage) : URLError(.badServerResponse)))
            bodyContinuation.finish()
        }
    }
}
