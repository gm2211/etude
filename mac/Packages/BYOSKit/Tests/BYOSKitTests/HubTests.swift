import Foundation
import Network
import Testing
@testable import BYOSKit

private let KEY = "sk-test-SECRET-KEY-123"

/// Fake provider backends behind the URL stub: every key provider, Anthropic, and xAI's device sign-in.
private final class HubFixture: @unchecked Sendable {
    let store = InMemorySecretStore()
    let clock = Clock()
    let accepted = Locked<Set<String>>([KEY, "access-1", "access-2", "sk-ant-oat01-abc"])
    let chatUnauthorized = Locked<Set<String>>([])
    let midStreamError = Locked(false)
    var stub: Stub!
    var hub: BYOSHub!

    init(claudePort: UInt16 = 0) {
        stub = Stub { [unowned self] r in try await self.respond(r) }
        var c = config(stub, store: store, clock: clock, sleep: { _ in })
        c.claudeLoopbackPort = claudePort
        hub = BYOSHub(configuration: c)
    }

    private func token(_ r: Recorded) -> String {
        r.header("x-api-key") ?? String((r.header("Authorization") ?? "").dropFirst("Bearer ".count))
    }

    private func respond(_ r: Recorded) async throws -> StubResponse {
        let url = r.url.absoluteString
        if url == XAIOAuth.deviceCodeURL {
            return .json(["device_code": "dev", "user_code": "ABCD-1234", "verification_uri": "https://x.ai/device",
                          "verification_uri_complete": "https://x.ai/device?c=ABCD-1234", "interval": 1, "expires_in": 300])
        }
        if url == XAIOAuth.tokenURL {
            let n = stub.requests(XAIOAuth.tokenURL).count
            return .json(["access_token": "access-\(n)", "refresh_token": "refresh-\(n)", "expires_in": 3600])
        }
        if url == ClaudeOAuth.tokenURL {
            return .json(["access_token": "access-1", "refresh_token": "refresh-1", "expires_in": 3600, "account": ["email_address": "me@example.test"]])
        }
        let t = token(r)
        if url == "https://openrouter.ai/api/v1/key" || url == CompatibleProvider.huggingFaceWhoAmI {
            return accepted.current.contains(t) ? .json(["data": ["label": "k"]]) : .json(["error": ["message": "No auth credentials found"]], status: 401)
        }
        if r.path.hasSuffix("/models") {
            guard accepted.current.contains(t) else { return .json(["error": ["message": "Incorrect API key \(t)"]], status: 401) }
            if r.url.host == "openrouter.ai" {
                return .json(["data": [["id": "a", "name": "A", "supported_parameters": ["tools"]], ["id": "b", "name": "B", "supported_parameters": ["tools"]]]])
            }
            if r.url.host == "api.anthropic.com" { return .json(["data": [["id": "a", "display_name": "A"], ["id": "b", "display_name": "B"]]]) }
            return .json(["data": [["id": "a", "name": "A"], ["id": "b", "name": "B"]]])
        }
        if r.path.hasSuffix("/messages") {
            guard accepted.current.contains(t) else { return .json(["error": ["message": "expired \(t)"]], status: 401) }
            return .text(sse([["type": "content_block_delta", "delta": ["type": "thinking_delta", "thinking": "hmm"]],
                              ["type": "content_block_delta", "delta": ["type": "text_delta", "text": "He"]],
                              ["type": "content_block_delta", "delta": ["type": "text_delta", "text": "llo"]], ["type": "message_stop"]]))
        }
        if r.path.hasSuffix("/chat/completions") {
            if chatUnauthorized.current.contains(t) || !accepted.current.contains(t) { return .json(["error": "expired \(t)"], status: 401) }
            if midStreamError.current { return .text(sse([["choices": [["delta": ["content": "He"]]]], ["error": "stopped"]])) }
            return .text(sse([["choices": [["delta": ["reasoning": "hmm"]]]], ["choices": [["delta": ["content": "He"]]]],
                              ["choices": [["delta": ["content": "llo"]]]], "data: [DONE]\n\n"]))
        }
        throw URLError(.badURL)
    }

    func run(_ provider: String, model: String? = nil, system: String = "", prompt: String = "p", maxTokens: Int? = nil,
             thinking: Locked<Int> = Locked(0)) async throws -> [String] {
        var out: [String] = []
        for try await chunk in hub.complete(provider: provider, model: model, system: system, prompt: prompt, maxTokens: maxTokens,
                                            onThinking: { thinking.withLock { $0 += 1 } }) { out.append(chunk) }
        return out
    }

    func runError(_ provider: String, model: String? = "a", prompt: String = "p") async -> BYOSError? {
        do { _ = try await run(provider, model: model, prompt: prompt); return nil } catch { return error as? BYOSError }
    }
}

/// A scripted adapter for the hub's own mechanics (chunking, throttling, supersede, cancellation, error mapping).
private struct FakeAdapter: ProviderAdapter {
    var meta = BYOSProviderInfo(id: "fake", name: "Fake", authKind: "oauth", setupText: "", setupURL: "", flow: "loopback")
    var models = [BYOSModel(id: "g1", name: "GPT 1")]
    var answer: @Sendable (String, String, String, Int?, @escaping @Sendable (String) -> Void, @escaping @Sendable () -> Void) async throws -> (String, Bool) = {
        model, system, prompt, _, _, think in think(); return ("\(model)|\(system)|\(prompt)", false)
    }
    var signInBody: @Sendable (@escaping @Sendable (String, String?) -> Void) async throws -> Bool = { _ in false }
    var listCount = Locked(0)

    func status() async throws -> (ready: Bool, account: String?) { (true, "gpt@example.com") }
    func listModels() async throws -> [BYOSModel] { listCount.withLock { $0 += 1 }; return models }
    func signIn(apiKey: String?, paste: Bool, emit: @escaping @Sendable (String, String?) -> Void) async throws -> Bool { try await signInBody(emit) }
    func signOut() async throws {}
    func complete(model: String, system: String, prompt: String, maxTokens: Int?, onDelta: @escaping @Sendable (String) -> Void,
                  onThinking: @escaping @Sendable () -> Void) async throws -> (text: String, streamed: Bool) {
        let (t, s) = try await answer(model, lengthHint(system, maxTokens), prompt, maxTokens, onDelta, onThinking)
        return (t, s)
    }
}

private func fakeHub(_ adapter: FakeAdapter, clock: Clock = Clock()) -> BYOSHub {
    let stub = Stub { _ in throw URLError(.badURL) }
    return BYOSHub(configuration: config(stub, clock: clock), adapters: [adapter])
}

private func collect(_ s: AsyncThrowingStream<String, Error>) async throws -> [String] {
    var out: [String] = []
    for try await c in s { out.append(c) }
    return out
}

private let keyProviders = ["claudeAPI", "openrouter", "groq", "huggingface", "grok"]

extension BYOS {
    @Suite struct Hub {
        @Test func providersInOrderWithAuthKindsAndSetupLinks() async {
            let f = HubFixture()
            let list = await f.hub.providers()
            #expect(list.map(\.id) == ["chatgpt", "claude", "claudeAPI", "openrouter", "grok", "groq", "huggingface"])
            let byId = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
            #expect(byId["chatgpt"]?.authKind == "oauth" && byId["claude"]?.authKind == "oauth" && byId["claude"]?.flow == "loopback+paste")
            #expect(byId["grok"]?.authKind == "both" && byId["grok"]?.flow == "device")
            for k in ["claudeAPI", "openrouter", "groq", "huggingface"] {
                #expect(byId[k]?.authKind == "apiKey" && byId[k]?.setupURL.hasPrefix("https://") == true)
            }
            #expect(list.allSatisfy { !$0.name.isEmpty })
        }

        @Test(arguments: keyProviders)
        func keyIsValidatedStoredOnlyInTheVaultNeverEchoedAndStreams(_ id: String) async throws {
            let f = HubFixture()
            #expect(try await f.hub.status(provider: id).ready == false)
            let s = try await f.hub.signIn(provider: id, apiKey: "  \(KEY) ")
            #expect(s == BYOSStatus(ready: true, account: "API key", models: [BYOSModel(id: "a", name: "A"), BYOSModel(id: "b", name: "B")], error: nil))
            let saved = try #require(f.store.snapshot["ai.\(id)"])
            #expect(try JSONDecoder().decode(KeyRecord.self, from: Data(saved.utf8)) == KeyRecord(kind: "key", key: KEY))
            #expect(!"\(s)".contains("SECRET"))
            let thinking = Locked(0)
            #expect(try await f.run(id, model: "b", system: "sys", prompt: "p", maxTokens: 30, thinking: thinking) == ["He", "llo"])
            #expect(thinking.current >= 1)
            let sent = try #require(f.stub.recorded.last)
            #expect(sent.header("x-api-key") == KEY || sent.header("Authorization") == "Bearer \(KEY)")
            #expect(sent.json["model"] as? String == "b")
            if id == "claudeAPI" {
                // Not an sk-ant-api key, so it is spent as a subscription token: the system goes in blocks, with no length hint.
                #expect(sent.json["system"] as? [[String: String]] == [["type": "text", "text": ClaudeOAuth.systemPrefix], ["type": "text", "text": "sys"]])
                #expect((sent.json["messages"] as? [[String: Any]])?.map { $0["role"] as? String } == ["user"])
            } else {
                let messages = sent.json["messages"] as? [[String: String]]
                #expect(messages == [["role": "system", "content": "sys\n\nKeep the answer under about 30 tokens."], ["role": "user", "content": "p"]])
            }
            try await f.hub.signOut(provider: id)
            #expect(f.store.snapshot["ai.\(id)"] == nil)
            #expect(await f.runError(id, model: nil)?.code == "reconnect-required")
        }

        @Test(arguments: keyProviders)
        func aRejectedKeyIsNotStoredAndItsTextIsRedacted(_ id: String) async throws {
            let f = HubFixture()
            do { _ = try await f.hub.signIn(provider: id, apiKey: "sk-test-WRONG-9"); Issue.record("expected failure") } catch let e as BYOSError {
                #expect(e.code == "auth-failed")
                #expect(e.message.contains("did not accept that key") && !e.message.contains("WRONG-9"))
            }
            #expect(f.store.snapshot["ai.\(id)"] == nil)
            await expectError("bad-request") { try await f.hub.signIn(provider: id, apiKey: "has space") }
            if id != "grok" { await expectError("bad-request") { try await f.hub.signIn(provider: id, apiKey: "") } }
            await expectError("bad-request") { try await f.hub.signIn(provider: id, apiKey: String(repeating: "k", count: 1025)) }
        }

        @Test func claudeAPIAcceptsAPastedSubscriptionToken() async throws {
            let f = HubFixture()
            #expect(try await f.hub.signIn(provider: "claudeAPI", apiKey: "sk-ant-oat01-abc").ready)
            #expect(f.stub.recorded.last?.header("Authorization") == "Bearer sk-ant-oat01-abc")
        }

        @Test func aStoredKeyTheProviderLaterRejectsShowsAsNotReady() async throws {
            let f = HubFixture()
            try await f.store.set("ai.groq", #"{"kind":"key","key":"revoked"}"#)
            let s = try await f.hub.status(provider: "groq")
            #expect(s.ready == false && s.error == "reconnect-required" && s.account == "API key")
        }

        @Test func statusCachesTheModelListForAMinute() async throws {
            let f = HubFixture()
            _ = try await f.hub.signIn(provider: "groq", apiKey: KEY)
            let n = f.stub.requests("/models").count
            _ = try await f.hub.status(provider: "groq")
            #expect(f.stub.requests("/models").count == n)
            f.clock.advance(61_000)
            _ = try await f.hub.status(provider: "groq")
            #expect(f.stub.requests("/models").count == n + 1)
        }

        @Test func publicErrorsRedactSecretsAndMapStatuses() {
            let e = PublicErrors.from(ProviderRequestError(message: "bad key sk-123 here", status: 429), secrets: ["sk-123"])
            #expect(e.code == "quota" && !e.message.contains("sk-123"))
            #expect(PublicErrors.from(TransportError.network).message == "The provider is unavailable. Try again later.")
            #expect(PublicErrors.from(ProviderRequestError(message: "", status: 401), who: "Groq") == BYOSError(code: "reconnect-required", message: "Groq rejected the credential."))
            let long = PublicErrors.from(ProviderRequestError(message: String(repeating: "x ", count: 300), status: 500))
            #expect(long.code == "unavailable" && long.message.utf16.count == 200)
            #expect(PublicErrors.publicize(NSError(domain: "secret-domain", code: 1)) == .opaque)
        }

        @Test func grokDeviceSignInReportsURLAndCodeAndCompletesWithTheSubscriptionToken() async throws {
            let f = HubFixture()
            let shown = Locked<(URL, String?)?>(nil)
            let s = try await f.hub.signIn(provider: "grok") { url, code in shown.withLock { $0 = (url, code) } }
            #expect(shown.current?.0.absoluteString == "https://x.ai/device?c=ABCD-1234" && shown.current?.1 == "ABCD-1234")
            #expect(s.ready && s.account == "Grok subscription")
            #expect(f.store.snapshot["ai.grok"] == nil && f.store.snapshot[GrokClient.recordKey] != nil)
            #expect(try await f.run("grok", model: "a") == ["He", "llo"])
            #expect(f.stub.requests("/chat/completions").last?.header("Authorization") == "Bearer access-1")
            try await f.hub.signOut(provider: "grok")
            #expect(try await f.hub.status(provider: "grok").ready == false)
        }

        @Test func grokA401BeforeTheFirstDeltaRefreshesOnceAndRetriesButNotAfter() async throws {
            let f = HubFixture()
            _ = try await f.hub.signIn(provider: "grok")
            f.chatUnauthorized.withLock { $0 = ["access-1"] }
            #expect(try await f.run("grok", model: "a") == ["He", "llo"])
            let chats = f.stub.requests("/chat/completions")
            #expect(chats.map { $0.header("Authorization") } == ["Bearer access-1", "Bearer access-2"])
            #expect(f.stub.requests(XAIOAuth.tokenURL).last?.form["grant_type"] == "refresh_token")
            f.midStreamError.withLock { $0 = true }
            let before = f.stub.requests("/chat/completions").count
            var deltas: [String] = []
            do { for try await c in f.hub.complete(provider: "grok", model: "a", system: "", prompt: "p") { deltas.append(c) } } catch {}
            #expect(deltas == ["He"] && f.stub.requests("/chat/completions").count == before + 1)
        }

        @Test func grokModelListGoesThroughTheSubscriptionToken() async throws {
            let f = HubFixture()
            _ = try await f.hub.signIn(provider: "grok")
            #expect(f.stub.requests("/models").last?.header("Authorization") == "Bearer access-1")
        }

        @Test func grokAPIKeyReplacesTheSubscriptionAndIsUsedDirectly() async throws {
            let f = HubFixture()
            _ = try await f.hub.signIn(provider: "grok")
            #expect(try await f.hub.signIn(provider: "grok", apiKey: KEY).ready)
            #expect(f.store.snapshot["ai.grok"] != nil)
            #expect(!(f.store.snapshot[GrokClient.recordKey] ?? "").contains("access-1"))
            let tokenCalls = f.stub.requests(XAIOAuth.tokenURL).count
            _ = try await f.run("grok", model: "a")
            #expect(f.stub.requests("/chat/completions").last?.header("Authorization") == "Bearer \(KEY)")
            #expect(f.stub.requests(XAIOAuth.tokenURL).count == tokenCalls)
        }

        @Test func claudeBusyPortFallsBackToPasteThenSubmitCodeFinishes() async throws {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            let blocker = try NWListener(using: params)
            let ready = OneShot<UInt16>()
            blocker.stateUpdateHandler = { if case .ready = $0 { ready.resolve(.success(blocker.port!.rawValue)) } }
            blocker.newConnectionHandler = { $0.cancel() }
            blocker.start(queue: .global())
            defer { blocker.cancel() }
            let f = HubFixture(claudePort: try await ready.value(onCancel: { CancellationError() }))
            let shown = Locked<URL?>(nil)
            let s = try await f.hub.signIn(provider: "claude") { url, _ in shown.withLock { $0 = url } }
            #expect(s.ready == false && s.awaitingCode)
            let url = try #require(shown.current?.absoluteString)
            #expect(query(url)["redirect_uri"] == ClaudeOAuth.pasteRedirectURI)
            await expectError("auth-failed") { try await f.hub.submitCode(provider: "claude", code: "CODE#wrong-state") }
            let done = try await f.hub.submitCode(provider: "claude", code: "CODE#\(query(url)["state"]!)")
            #expect(done.ready && done.account == "me@example.test" && done.models.map(\.id) == ["a", "b"])
            try await f.hub.signOut(provider: "claude")
            #expect(try await f.hub.status(provider: "claude").ready == false)
            await expectError("bad-request") { try await f.hub.submitCode(provider: "groq", code: "x") }
        }

        @Test func claudeExplicitPasteModeSkipsTheLoopback() async throws {
            let f = HubFixture()
            let shown = Locked<URL?>(nil)
            let s = try await f.hub.signIn(provider: "claude", paste: true) { url, _ in shown.withLock { $0 = url } }
            #expect(s.awaitingCode)
            #expect(query(shown.current!.absoluteString)["redirect_uri"] == ClaudeOAuth.pasteRedirectURI)
        }

        @Test func claudeStreamsWithARealTokenCap() async throws {
            let f = HubFixture()
            let state = ClaudeState(version: 1, tokens: ClaudeTokens(access: "access-1", refresh: "r", expiresAt: f.clock.nowMs() + 3_600_000, label: "me@example.test"))
            try await f.store.set(ClaudeClient.recordKey, String(decoding: try JS.encoder().encode(state), as: UTF8.self))
            let s = try await f.hub.status(provider: "claude")
            #expect(s.ready && s.account == "me@example.test")
            #expect(try await f.run("claude", model: "claude-sonnet-5-5", system: "sys", maxTokens: 200) == ["He", "llo"])
            // A thinking model keeps a 4096 floor; others get the cap as asked.
            #expect(try #require(f.stub.requests("/messages").last).json["max_tokens"] as? Int == 4096)
            _ = try await f.run("claude", model: "claude-haiku-4-5", system: "sys", maxTokens: 200)
            let body = try #require(f.stub.requests("/messages").last).json
            #expect(body["max_tokens"] as? Int == 200 && body["model"] as? String == "claude-haiku-4-5")
            let blocks = body["system"] as? [[String: String]]
            #expect(blocks?.map { $0["text"] } == [ClaudeOAuth.systemPrefix, "sys"])
        }

        @Test func nonStreamedAnswersGetTheLengthHintAndArriveIn48CharacterChunks() async throws {
            var a = FakeAdapter()
            a.answer = { model, system, prompt, _, _, _ in ("\(model)|\(system)|\(prompt)" + String(repeating: "é", count: 100), false) }
            let hub = fakeHub(a)
            let chunks = try await collect(hub.complete(provider: "fake", system: "sys", prompt: "p", maxTokens: 50))
            let text = chunks.joined()
            #expect(text.hasPrefix("g1|sys\n\nKeep the answer under about 50 tokens.|p"))
            #expect(chunks.dropLast().allSatisfy { $0.count == 48 } && chunks.count == (text.count + 47) / 48)
        }

        @Test func thinkingIsThrottledToOncePerSecond() async throws {
            let clock = Clock()
            var a = FakeAdapter()
            a.answer = { _, _, _, _, delta, think in
                for _ in 0..<5 { think() }
                clock.advance(1000)
                think(); think()
                delta("ok")
                return ("ok", true)
            }
            let count = Locked(0)
            let out = try await collect(fakeHub(a, clock: clock).complete(provider: "fake", system: "", prompt: "p", onThinking: { count.withLock { $0 += 1 } }))
            #expect(out == ["ok"] && count.current == 2)
        }

        @Test func aNewSignInSupersedesOneInProgress() async throws {
            let started = Locked(0)
            var a = FakeAdapter()
            a.signInBody = { _ in
                let n = started.withLock { $0 += 1; return $0 }
                if n == 1 { try await Task.sleep(nanoseconds: 30_000_000_000) }
                return false
            }
            let hub = fakeHub(a)
            let first = Task { try await hub.signIn(provider: "fake") }
            try await waitUntil { started.current == 1 }
            #expect(try await hub.signIn(provider: "fake").ready)
            await expectError("canceled") { try await first.value }
        }

        @Test func cancelingTheCallerCancelsTheSignIn() async throws {
            let started = Locked(false)
            var a = FakeAdapter()
            a.signInBody = { _ in started.withLock { $0 = true }; try await Task.sleep(nanoseconds: 30_000_000_000); return false }
            let hub = fakeHub(a)
            let t = Task { try await hub.signIn(provider: "fake") }
            try await waitUntil { started.current }
            t.cancel()
            await expectError("canceled") { try await t.value }
        }

        @Test func cancelingTheConsumerCancelsTheHTTPRequest() async throws {
            let got = Locked(false)
            let stub = Stub { r in
                if r.path.hasSuffix("/models") { return .json(["data": [["id": "a"]]]) }
                var s = StubResponse.text(sse([["choices": [["delta": ["content": "first"]]]]]))
                s.hang = true
                return s
            }
            let store = InMemorySecretStore()
            try await store.set("ai.groq", String(decoding: JS.data(["kind": "key", "key": KEY]), as: UTF8.self))
            let hub = BYOSHub(configuration: config(stub, store: store))
            let t = Task {
                for try await _ in hub.complete(provider: "groq", model: "a", system: "", prompt: "p") { got.withLock { $0 = true } }
            }
            try await waitUntil { got.current }
            t.cancel()
            _ = await t.result
            try await waitUntil { stub.stopped.current > 0 }
        }

        @Test func requestValidationAndOpaqueErrors() async throws {
            var a = FakeAdapter()
            a.answer = { _, _, _, _, _, _ in throw NSError(domain: "internal secret detail", code: 7) }
            let hub = fakeHub(a)
            do { _ = try await collect(hub.complete(provider: "fake", system: "", prompt: "p")); Issue.record("expected failure") } catch let e as BYOSError {
                #expect(e == .opaque && !e.message.contains("secret"))
            }
            await expectError("bad-request") { try await collect(hub.complete(provider: "fake", system: "", prompt: "  ")) }
            await expectError("bad-request") { try await collect(hub.complete(provider: "nope", system: "", prompt: "p")) }
            await expectError("bad-request") { try await collect(hub.complete(provider: "fake", model: String(repeating: "m", count: 201), system: "", prompt: "p")) }
            await expectError("bad-request") { try await hub.status(provider: String(repeating: "x", count: 41)) }
            var empty = FakeAdapter()
            empty.models = []
            await expectError("unavailable") { try await collect(fakeHub(empty).complete(provider: "fake", system: "", prompt: "p")) }
        }

        @Test func keychainWorksRoundTripsAThrowawayItem() async {
            let store = InMemorySecretStore()
            let hub = BYOSHub(configuration: config(Stub { _ in throw URLError(.badURL) }, store: store))
            #expect(await hub.keychainWorks())
            #expect(store.snapshot.isEmpty)
            let broken = BYOSHub(configuration: BYOSConfiguration(secretStore: FlakyStore.failing()))
            #expect(await broken.keychainWorks() == false)
        }
    }
}

extension FlakyStore {
    static func failing() -> FlakyStore {
        let s = FlakyStore()
        s.failWrites.withLock { $0 = true }
        return s
    }
}
