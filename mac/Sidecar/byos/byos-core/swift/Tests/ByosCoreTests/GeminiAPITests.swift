import Foundation
import XCTest
@testable import ByosCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Runs the vectors @byos/providers' TypeScript Gemini tests use (conformance/gemini.json), then the
/// client against a URLProtocol stub. No real key and no network.
final class GeminiAPITests: XCTestCase {
    /// A count too big for an Int is dropped rather than crashing the app.
    func testAnAbsurdTokenCountDoesNotCrash() throws {
        var reader = GeminiAPI.StreamReader()
        _ = try reader.consume(#"data: {"candidates":[{"content":{"parts":[{"text":"hi"}]}}],"usageMetadata":{"promptTokenCount":1e30,"candidatesTokenCount":2}}"#)
        XCTAssertEqual(try reader.finish(), [.usage(inputTokens: nil, outputTokens: 2), .done])
    }

    static let vectorsURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("conformance/gemini.json")

    static func vectors() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: vectorsURL)) as? [String: Any])
    }

    static func list(_ vectors: [String: Any], _ name: String) -> [[String: Any]] {
        vectors[name] as? [[String: Any]] ?? []
    }

    static func turns(_ rows: Any?) -> [GeminiAPI.Turn] {
        (rows as? [[String: String]] ?? []).map { GeminiAPI.Turn(role: .init(rawValue: $0["role"] ?? "user") ?? .user, content: $0["content"] ?? "") }
    }

    static func same(_ actual: [String: Any], _ expected: Any?) -> Bool {
        guard let expected = expected as? [String: Any] else { return false }
        return NSDictionary(dictionary: actual).isEqual(to: expected)
    }

    /// An event as the vectors write it.
    static func vector(_ event: GeminiEvent) -> [String: Any] {
        switch event {
        case .text(let text): return ["type": "text", "text": text]
        case .reasoning(let text): return ["type": "reasoning", "text": text]
        case .search(let query): return ["type": "search", "query": query]
        case .source(let url, let title): return ["type": "source", "url": url, "title": title]
        case .usage(let input, let output):
            var out: [String: Any] = ["type": "usage"]
            if let input { out["inputTokens"] = input }
            if let output { out["outputTokens"] = output }
            return out
        case .done: return ["type": "done"]
        }
    }

    // MARK: Vectors

    func testConstants() throws {
        let c = try XCTUnwrap(Self.vectors()["constants"] as? [String: String])
        XCTAssertEqual(GeminiAPI.apiKeyURL.absoluteString, c["apiKeyUrl"])
        XCTAssertEqual(GeminiAPI.baseURL.absoluteString, c["baseUrl"])
        XCTAssertEqual(GeminiAPI.defaultImageModel, c["defaultImageModel"])
        XCTAssertEqual(GeminiAPI.provider, BusyProvider(name: "Gemini", credential: .apiKey))
    }

    func testThinkingLevels() throws {
        for row in Self.list(try Self.vectors(), "thinkingLevels") {
            let effort = row["effort"] as? String
            XCTAssertEqual(GeminiAPI.thinkingLevel(effort: effort), row["expect"] as? String, "effort \(effort ?? "nil")")
        }
    }

    func testChatBodiesAndUrls() throws {
        let rows = Self.list(try Self.vectors(), "chatBodies")
        XCTAssertFalse(rows.isEmpty)
        for row in rows {
            let name = row["name"] as? String ?? ""
            let body = GeminiAPI.chatBody(turns: Self.turns(row["messages"]), webSearch: row["webSearch"] as? Bool ?? false, effort: row["effort"] as? String)
            XCTAssertTrue(Self.same(body, row["expect"]), name)
            XCTAssertEqual(try GeminiAPI.chatURL(model: row["model"] as? String ?? "").absoluteString, row["expectUrl"] as? String, name)
        }
    }

    func testInvalidModelIds() throws {
        for id in try XCTUnwrap(Self.vectors()["invalidModelIds"] as? [String]) {
            XCTAssertNil(GeminiAPI.modelID(id), id)
            XCTAssertThrowsError(try GeminiAPI.chatURL(model: id)) { error in
                XCTAssertEqual(error as? GeminiError, GeminiError(status: 400, message: "Choose a Gemini model first."), id)
            }
        }
    }

    func testModelListFilteredDedupedAndNewestFirst() throws {
        let models = try XCTUnwrap(Self.vectors()["models"] as? [String: Any])
        var seen = Set<String>()
        var parsed: [GeminiAPI.Model] = []
        for page in try XCTUnwrap(models["pages"] as? [[String: Any]]) {
            parsed += GeminiAPI.parseModels(page["models"], seen: &seen)
        }
        let expected = try XCTUnwrap(models["expect"] as? [[String: Any]]).map {
            GeminiAPI.Model(id: $0["id"] as? String ?? "", name: $0["name"] as? String ?? "", reasoningEfforts: $0["reasoningEfforts"] as? [String] ?? [])
        }
        XCTAssertEqual(GeminiAPI.sortModels(parsed), expected)
        let urls = try XCTUnwrap(models["expectUrls"] as? [String])
        XCTAssertEqual(GeminiAPI.modelsURL().absoluteString, urls[0])
        XCTAssertEqual(GeminiAPI.modelsURL(pageToken: "next page/1").absoluteString, urls[1])
        XCTAssertEqual(GeminiAPI.parseModels("not rows", seen: &seen), [])
    }

    func testInvalidKeyAnswerIsA401() throws {
        for row in Self.list(try Self.vectors(), "invalidKeyStatus") {
            let status = GeminiAPI.status(for: row["status"] as? Int ?? 0, body: Data((row["body"] as? String ?? "").utf8))
            XCTAssertEqual(status, row["expect"] as? Int, row["name"] as? String ?? "")
        }
    }

    func testStreamsRunTheSharedVectors() throws {
        let vectors = try Self.vectors()
        let key = try XCTUnwrap(vectors["key"] as? String)
        for row in Self.list(vectors, "streams") {
            let name = row["name"] as? String ?? ""
            var lines = SSELineBuffer()
            var reader = GeminiAPI.StreamReader(key: key)
            var events: [GeminiEvent] = []
            var failure: GeminiError?
            do {
                for chunk in row["chunks"] as? [String] ?? [] {
                    for line in lines.append(Data(chunk.utf8)) { events += try reader.consume(line) }
                }
                for line in lines.finish() { events += try reader.consume(line) }
                events += try reader.finish()
            } catch let error as GeminiError {
                failure = error
            }
            if let expectError = row["expectError"] as? String {
                XCTAssertEqual(failure?.message, expectError, name)
                XCTAssertFalse(failure?.message.contains(key) ?? false, name)
            } else {
                XCTAssertNil(failure, name)
                let actual = events.map(Self.vector)
                let expected = row["expect"] as? [[String: Any]] ?? []
                XCTAssertEqual(actual.count, expected.count, name)
                for (a, e) in zip(actual, expected) { XCTAssertTrue(NSDictionary(dictionary: a).isEqual(to: e), "\(name): \(a) vs \(e)") }
            }
        }
    }

    func testImageBodiesUrlsAndValidation() throws {
        let vectors = try Self.vectors()
        for row in Self.list(vectors, "imageBodies") {
            let name = row["name"] as? String ?? ""
            let body = try GeminiAPI.imageBody(prompt: row["prompt"] as? String ?? "", aspectRatio: row["aspectRatio"] as? String)
            XCTAssertTrue(Self.same(body, row["expect"]), name)
            XCTAssertEqual(try GeminiAPI.imageURL(model: row["model"] as? String).absoluteString, row["expectUrl"] as? String, name)
        }
        for id in try XCTUnwrap(vectors["invalidImageModels"] as? [String]) {
            XCTAssertThrowsError(try GeminiAPI.imageURL(model: id), id)
        }
        for ratio in try XCTUnwrap(vectors["invalidAspectRatios"] as? [String]) {
            XCTAssertThrowsError(try GeminiAPI.imageBody(prompt: "owl", aspectRatio: ratio), ratio)
        }
        XCTAssertThrowsError(try GeminiAPI.imageBody(prompt: "  "))
    }

    func testFinalImageExtraction() throws {
        for row in Self.list(try Self.vectors(), "imageExtraction") {
            let image = GeminiAPI.finalImage(in: row["payload"])
            if let expected = row["expect"] as? [String: String] {
                XCTAssertEqual(image, GeminiAPI.Image(mime: expected["mime"] ?? "", base64: expected["base64"] ?? ""), row["name"] as? String ?? "")
            } else {
                XCTAssertNil(image, row["name"] as? String ?? "")
            }
        }
        XCTAssertEqual(GeminiAPI.Image(mime: "image/png", base64: "ZmluYWw=").data, Data("final".utf8))
    }

    func testChatModelWords() {
        XCTAssertTrue(GeminiAPI.isChatModel("gemini-3-flash"))
        XCTAssertTrue(GeminiAPI.isChatModel("gemini-2.5-flash-lite"))
        for id in ["gemini-3.1-flash-image", "imagen-4.0", "veo-3", "gemini-embedding-001", "gemini-2.5-flash-tts", "lyria-2", "gemini-3-pro-image-preview"] {
            XCTAssertFalse(GeminiAPI.isChatModel(id), id)
        }
    }

    func testLinesSplitBetweenBytesOfOneCharacter() {
        let bytes = Array("data: héllo\r\nlast".utf8)
        let cut = bytes.firstIndex(of: 0xC3)! + 1
        var buffer = SSELineBuffer()
        XCTAssertEqual(buffer.append(Data(bytes[..<cut])), [])
        XCTAssertEqual(buffer.append(Data(bytes[cut...])), ["data: héllo"])
        XCTAssertEqual(buffer.finish(), ["last"])
        XCTAssertEqual(buffer.finish(), [])
    }

    func testTheKeyFitsATokenStore() {
        let tokens = GeminiClient.tokens(forKey: "  synthetic-gemini-key-123\n")
        XCTAssertEqual(tokens.accessToken, "synthetic-gemini-key-123")
        XCTAssertFalse(tokens.needsRefresh(within: 60 * 60 * 24 * 365 * 100))
        let store = MemoryTokenStore(tokens)
        XCTAssertEqual(store.load()?.accessToken, "synthetic-gemini-key-123")
    }
}

// MARK: - The client, against a stub

/// Answers every request from `handler`; nothing leaves the process.
final class GeminiStubProtocol: URLProtocol {
    enum Reply {
        case respond(status: Int, headers: [String: String], chunks: [Data], finish: Bool)
        case redirect(String)
    }
    struct Seen { var url: URL; var method: String?; var headers: [String: String]; var body: Data }

    private static let lock = NSLock()
    private static var handler: ((URLRequest) -> Reply)?
    private static var seenRequests: [Seen] = []
    private static var stoppedCount = 0

    static func install(_ handler: @escaping (URLRequest) -> Reply) {
        lock.lock(); defer { lock.unlock() }
        self.handler = handler
        seenRequests = []
        stoppedCount = 0
    }
    static var seen: [Seen] { lock.lock(); defer { lock.unlock() }; return seenRequests }
    static var stopped: Int { lock.lock(); defer { lock.unlock() }; return stoppedCount }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GeminiStubProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private func bodyData() -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }

    override func startLoading() {
        let record = Seen(url: request.url!, method: request.httpMethod, headers: request.allHTTPHeaderFields ?? [:], body: bodyData())
        Self.lock.lock()
        Self.seenRequests.append(record)
        let handler = Self.handler
        Self.lock.unlock()
        guard let reply = handler?(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        switch reply {
        case .respond(let status, let headers, let chunks, let finish):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks { client?.urlProtocol(self, didLoad: chunk) }
            if finish { client?.urlProtocolDidFinishLoading(self) }
        case .redirect(let location):
            let response = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": location])!
            var next = URLRequest(url: URL(string: location)!)
            next.allHTTPHeaderFields = request.allHTTPHeaderFields
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            // A refused redirect leaves the redirect answer itself as the result.
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        Self.lock.lock()
        Self.stoppedCount += 1
        Self.lock.unlock()
    }
}

final class GeminiClientTests: XCTestCase {
    static let key = "synthetic-gemini-key-123"
    let turns = [GeminiAPI.Turn(role: .user, content: "hi")]

    func client(key: String = GeminiClientTests.key) -> GeminiClient {
        GeminiClient(apiKey: key, session: GeminiStubProtocol.session(), cooldowns: BusyCooldowns())
    }

    static func ok(_ text: String) -> Data {
        Data("data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"\(text)\"}]}}]}\n\n".utf8)
    }

    static func json(_ object: Any, status: Int = 200, headers: [String: String] = [:]) -> GeminiStubProtocol.Reply {
        .respond(status: status, headers: headers, chunks: [(try? JSONSerialization.data(withJSONObject: object)) ?? Data()], finish: true)
    }

    func collect(_ client: GeminiClient, model: String = "gemini-3-flash") async throws -> [GeminiEvent] {
        var events: [GeminiEvent] = []
        for try await event in client.stream(model: model, turns: turns) { events.append(event) }
        return events
    }

    static let invalidKey: [String: Any] = [
        "error": ["code": 400, "status": "INVALID_ARGUMENT", "message": "API key not valid. Please pass a valid API key.",
                  "details": [["@type": "type.googleapis.com/google.rpc.ErrorInfo", "reason": "API_KEY_INVALID"]]],
    ]

    func testTheKeyTravelsOnlyInTheHeader() async throws {
        GeminiStubProtocol.install { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix(":streamGenerateContent") { return .respond(status: 200, headers: [:], chunks: [Self.ok("ok")], finish: true) }
            if path.hasSuffix(":generateContent") {
                return Self.json(["candidates": [["content": ["parts": [["inlineData": ["mimeType": "image/png", "data": "ZmluYWw="]]]]]]])
            }
            return Self.json(["models": [["name": "models/gemini-3-flash", "supportedGenerationMethods": ["generateContent"]]]])
        }
        let gemini = client()
        let models = try await gemini.models()
        XCTAssertEqual(models.map(\.id), ["gemini-3-flash"])
        let events = try await collect(gemini)
        XCTAssertEqual(events, [.text("ok"), .done])
        let images = try await gemini.images(prompt: "an owl", aspectRatio: "16:9")
        XCTAssertEqual(images, [GeminiAPI.Image(mime: "image/png", base64: "ZmluYWw=")])

        let seen = GeminiStubProtocol.seen
        XCTAssertEqual(seen.count, 3)
        for call in seen {
            XCTAssertEqual(call.headers["x-goog-api-key"], Self.key)
            XCTAssertEqual(call.url.host, "generativelanguage.googleapis.com")
            XCTAssertFalse(call.url.absoluteString.contains(Self.key))
            XCTAssertFalse(String(decoding: call.body, as: UTF8.self).contains(Self.key))
            XCTAssertNil(call.headers["Authorization"])
        }
        XCTAssertNotEqual(seen[0].method, "POST")
        XCTAssertEqual(seen[1].method, "POST")
        XCTAssertEqual(seen[1].headers.first { $0.key.lowercased() == "content-type" }?.value, "application/json")
        let streamBody = try XCTUnwrap(JSONSerialization.jsonObject(with: seen[1].body) as? [String: Any])
        XCTAssertTrue(GeminiAPITests.same(GeminiAPI.chatBody(turns: turns), streamBody))
        XCTAssertEqual(seen[2].url.absoluteString, "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.1-flash-image:generateContent")
        let imageBody = try XCTUnwrap(JSONSerialization.jsonObject(with: seen[2].body) as? [String: Any])
        XCTAssertTrue(GeminiAPITests.same(try GeminiAPI.imageBody(prompt: "an owl", aspectRatio: "16:9"), imageBody))
    }

    func testModelsReadEveryPageNewestFirst() async throws {
        GeminiStubProtocol.install { request in
            if request.url?.query?.contains("pageToken=") == true {
                return Self.json(["models": [["name": "models/gemini-4-x", "supportedGenerationMethods": ["generateContent"]]]])
            }
            return Self.json([
                "models": [["name": "models/gemini-2.5-flash", "supportedGenerationMethods": ["generateContent"]]],
                "nextPageToken": "next page/1",
            ])
        }
        let models = try await client().models()
        XCTAssertEqual(models.map(\.id), ["gemini-4-x", "gemini-2.5-flash"])
        XCTAssertEqual(GeminiStubProtocol.seen.map(\.url.absoluteString), [
            "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000",
            "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000&pageToken=next%20page%2F1",
        ])
    }

    func testARedirectIsRefusedAndNothingIsSentOn() async throws {
        GeminiStubProtocol.install { _ in .redirect("https://evil.example/steal") }
        let gemini = client()
        for run in [
            { _ = try await gemini.models() },
            { _ = try await self.collect(gemini) },
            { _ = try await gemini.images(prompt: "owl") },
        ] as [() async throws -> Void] {
            do {
                try await run()
                XCTFail("a redirect must fail")
            } catch let error as GeminiError {
                XCTAssertEqual(error.status, 302)
                XCTAssertEqual(error.message, GeminiAPI.redirectMessage)
            }
        }
        XCTAssertTrue(GeminiStubProtocol.seen.allSatisfy { $0.url.host == "generativelanguage.googleapis.com" })
    }

    func testABadKeyIsAFriendly401ForEveryCall() async throws {
        GeminiStubProtocol.install { _ in Self.json(Self.invalidKey, status: 400) }
        let gemini = client()
        for run in [
            { _ = try await gemini.models() },
            { _ = try await self.collect(gemini) },
            { _ = try await gemini.images(prompt: "owl") },
        ] as [() async throws -> Void] {
            do {
                try await run()
                XCTFail("a bad key must fail")
            } catch let error as GeminiError {
                XCTAssertEqual(error.status, 401)
                XCTAssertTrue(error.isBadKey)
                XCTAssertEqual(error.message, "Gemini rejected the API key. Check it in Settings.")
            }
        }
    }

    func testOtherFailuresStayTheirOwnStatusAndNeverEchoTheKey() async throws {
        let other: [String: Any] = ["error": ["code": 400, "status": "INVALID_ARGUMENT", "message": "Unknown name for \(Self.key)", "details": [["reason": "SOMETHING_ELSE"]]]]
        GeminiStubProtocol.install { _ in Self.json(other, status: 400) }
        do {
            _ = try await collect(client())
            XCTFail("a 400 must fail")
        } catch let error as GeminiError {
            XCTAssertEqual(error.status, 400)
            XCTAssertFalse(error.isBadKey)
            XCTAssertFalse(error.message.contains(Self.key))
            XCTAssertTrue(error.message.contains("[redacted]"))
        }
        GeminiStubProtocol.install { _ in Self.json(["error": ["message": "slow down"]], status: 429, headers: ["retry-after": "120"]) }
        do {
            _ = try await client().models()
            XCTFail("a long rate limit must fail")
        } catch let error as GeminiError {
            XCTAssertEqual(error.status, 429)
            XCTAssertTrue(error.message.contains("Gemini has hit your account's rate limit"), error.message)
        }
    }

    func testMissingKeyFailsBeforeAnyRequest() async throws {
        GeminiStubProtocol.install { _ in Self.json([:]) }
        do {
            _ = try await collect(client(key: "  "))
            XCTFail("no key must fail")
        } catch let error as GeminiError {
            XCTAssertTrue(error.isBadKey)
            XCTAssertEqual(error.message, GeminiAPI.missingKeyMessage)
        }
        XCTAssertTrue(GeminiStubProtocol.seen.isEmpty)
    }

    func testAKeyInATokenStoreIsRead() async throws {
        GeminiStubProtocol.install { _ in Self.json(["models": []]) }
        let store = MemoryTokenStore(GeminiClient.tokens(forKey: Self.key))
        _ = try await GeminiClient(store: store, session: GeminiStubProtocol.session(), cooldowns: BusyCooldowns()).models()
        XCTAssertEqual(GeminiStubProtocol.seen.first?.headers["x-goog-api-key"], Self.key)
    }

    func testChunksSplitMidLineAndMidCharacterAreStitched() async throws {
        let whole = Data("data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"h\u{e9}llo\"}]}}]}\n\ndata: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\" w\"}]}}]}\n\n".utf8)
        let accent = whole.firstIndex(of: 0xC3)! + 1
        let cuts = [10, accent, whole.count - 7]
        var chunks: [Data] = []
        var start = 0
        for cut in cuts + [whole.count] {
            chunks.append(whole[start..<cut])
            start = cut
        }
        GeminiStubProtocol.install { _ in .respond(status: 200, headers: [:], chunks: chunks, finish: true) }
        let events = try await collect(client())
        XCTAssertEqual(events, [.text("h\u{e9}llo"), .text(" w"), .done])
    }

    func testAnEmptyAnswerIsAnError() async throws {
        GeminiStubProtocol.install { _ in .respond(status: 200, headers: [:], chunks: [Data("data: {\"candidates\":[{\"finishReason\":\"SAFETY\"}]}\n\n".utf8)], finish: true) }
        do {
            _ = try await collect(client())
            XCTFail("a refusal must fail")
        } catch let error as GeminiError {
            XCTAssertEqual(error.message, GeminiAPI.declinedMessage)
        }
    }

    func testCancellingTheReaderCancelsTheRequest() async throws {
        // One event, then the connection stays open: only a cancel can end it.
        GeminiStubProtocol.install { _ in .respond(status: 200, headers: ["Content-Type": "text/event-stream"], chunks: [Self.ok("first")], finish: false) }
        let gemini = client()
        let gotFirst = expectation(description: "first event")
        let reader = Task {
            var count = 0
            for try await event in gemini.stream(model: "gemini-3-flash", turns: turns) {
                if case .text = event { count += 1; gotFirst.fulfill() }
            }
            return count
        }
        await fulfillment(of: [gotFirst], timeout: 10)
        XCTAssertEqual(GeminiStubProtocol.stopped, 0)
        reader.cancel()
        for _ in 0..<100 where GeminiStubProtocol.stopped == 0 { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertGreaterThanOrEqual(GeminiStubProtocol.stopped, 1, "the request must be stopped")
        _ = try? await reader.value
    }

    func testImagesNeedAnImageAndAValidCount() async throws {
        GeminiStubProtocol.install { _ in Self.json(["candidates": [["content": ["parts": [["text": "I cannot draw that"]]]]]]) }
        let gemini = client()
        do {
            _ = try await gemini.images(prompt: "owl")
            XCTFail("no image must fail")
        } catch let error as GeminiError {
            XCTAssertEqual(error.message, "Gemini answered without an image. Try a different prompt.")
        }
        for n in [0, 5] {
            do {
                _ = try await gemini.images(prompt: "owl", n: n)
                XCTFail("n \(n) must fail")
            } catch let error as GeminiError {
                XCTAssertEqual(error.status, 400)
            }
        }
    }
}
