import Foundation
import Testing
@testable import BYOSKit

/// A secret store that can be told to fail writes.
struct FlakyStore: BYOSSecretStore {
    let inner = InMemorySecretStore()
    let failWrites = Locked(false)
    func get(_ key: String) async throws -> String? { try await inner.get(key) }
    func set(_ key: String, _ value: String) async throws {
        if failWrites.current { throw NSError(domain: "synthetic-storage-secret", code: 1) }
        try await inner.set(key, value)
    }
    func delete(_ key: String) async throws { try await inner.delete(key) }
}

private struct Controls {
    var refreshes = 0, exchanges = 0, inference = 0
    var holdRefresh = false, holdInference = false, released = false, refreshStarted = false
    var refreshError = "", omitReplacement = false, revokeFailure = false, authFailure = false, holdOpen = false
    var callbackClient = "oaiapp_lifecycle", subject = "subject-a", scope = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
    var claims: [String: Any] = [:]
    var unknownKey = false, badSignature = false
    var discoveryJwks = "https://auth.openai.com/.well-known/jwks.json"
    var models: [[String: Any]] = [["slug": "test-model", "display_name": "Test model", "visibility": "list"]]
    var stream = sse([["type": "response.completed", "response": ["status": "completed", "output": [
        ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "{\"draft\":true}"]]]]]]])
    var responseStatus = 200, responseBody = ""
    var requestBody: [String: Any] = [:]
    var callbackMutation: (@Sendable ([(String, String)]) -> [(String, String)])?
    var callbackStatus: Int?, callbackText = ""
}

private final class GPTFixture: @unchecked Sendable {
    let clock = Clock(Date().timeIntervalSince1970 * 1000)
    let store = FlakyStore()
    let c = Locked(Controls())
    let authorization = Locked<String?>(nil)
    let es = ES256Signer(kid: "test")
    let rs: RS256Signer?
    let useRSA: Bool
    var stub: Stub!
    var client: ChatGPTClient!

    init(rsa: Bool = false) {
        useRSA = rsa
        rs = rsa ? RS256Signer(kid: "security-test") : nil
        stub = Stub { [unowned self] r in try await self.respond(r) }
        client = makeClient()
    }

    func makeClient() -> ChatGPTClient { ChatGPTClient(appName: "Étude", store: store, http: HTTP(session: stub.session), nowMs: clock.nowMs, signInTimeout: 20) }

    var auth: [String: String] { query(authorization.current ?? "") }
    var saved: String? { store.inner.snapshot[ChatGPTClient.recordKey] }
    func advance() { clock.advance(3_550_000) }
    func release() { c.withLock { $0.released = true } }
    func waitStarted() async throws { try await waitUntil { self.c.current.refreshStarted } }
    func bumpRevision() async throws {
        var v = JS.record(JS.parse(Data(saved!.utf8)))!
        v["revision"] = (v["revision"] as! Int) + 1
        try await store.inner.set(ChatGPTClient.recordKey, String(decoding: JS.data(v), as: UTF8.self))
    }

    var open: @Sendable (String) -> Void {
        { [self] url in
            authorization.withLock { $0 = url }
            let ctl = c.current
            if ctl.holdOpen { return }
            let q = query(url)
            var items: [(String, String)] = [("state", q["state"]!), ("code", "fake-code"), ("client_id", ctl.callbackClient)]
            if let m = ctl.callbackMutation { items = m(items) }
            let target = "\(q["redirect_uri"]!)?\(Form.encode(items))"
            Task {
                let (status, text) = (try? await realGET(target)) ?? (-1, "")
                self.c.withLock { $0.callbackStatus = status; $0.callbackText = text }
            }
        }
    }

    private func idToken(_ form: [String: String]) -> String {
        let ctl = c.current
        let now = Int(clock.nowMs() / 1000)
        var claims: [String: Any] = ["sub": ctl.subject, "email": "same@example.test", "nonce": auth["nonce"] ?? "", "iss": "https://auth.openai.com",
                                     "aud": ctl.callbackClient, "iat": now, "exp": now + 3600]
        for (k, v) in ctl.claims { claims[k] = v }
        let kid = ctl.unknownKey ? "unknown-key" : nil
        if let rs { return rs.sign(claims, kid: kid, corrupt: ctl.badSignature) }
        return es.sign(claims, kid: kid)
    }

    private func respond(_ r: Recorded) async throws -> StubResponse {
        let path = r.path
        if path.hasSuffix("openid-configuration") {
            return .json(["issuer": "https://auth.openai.com", "jwks_uri": c.current.discoveryJwks, "revocation_endpoint": "https://auth.openai.com/oauth/revoke"])
        }
        if path.hasSuffix("jwks.json") { return .json(["keys": [rs?.jwk ?? es.jwk]]) }
        if path.hasSuffix("/token") {
            let form = r.form
            #expect(form["resource"] == "https://api.openai.com/v1")
            #expect(r.header("Content-Type") == "application/x-www-form-urlencoded")
            if form["grant_type"] == "refresh_token" {
                c.withLock { $0.refreshes += 1; $0.refreshStarted = true }
                while c.current.holdRefresh && !c.current.released { try await Task.sleep(nanoseconds: 2_000_000) }
                let ctl = c.current
                if !ctl.refreshError.isEmpty { return .json(["error": ctl.refreshError], status: ctl.refreshError == "server_error" ? 503 : 400) }
                var body: [String: Any] = ["access_token": "rotated-access", "token_type": "Bearer", "expires_in": 3600]
                if !ctl.omitReplacement { body["refresh_token"] = "rotated-refresh" }
                return .json(body)
            }
            c.withLock { $0.exchanges += 1 }
            #expect(form["grant_type"] == "authorization_code")
            #expect(Crypto.s256(form["code_verifier"] ?? "") == auth["code_challenge"])
            #expect(form["redirect_uri"] == auth["redirect_uri"])
            #expect(form["client_id"] == c.current.callbackClient)
            if c.current.authFailure { return .json(["error": "invalid_grant"], status: 400) }
            return .json(["access_token": "first-access", "refresh_token": "first-refresh", "id_token": idToken(form), "token_type": "Bearer",
                          "expires_in": 3600, "scope": c.current.scope])
        }
        if path.hasSuffix("/revoke") { return StubResponse(status: c.current.revokeFailure ? 503 : 200) }
        if path.hasSuffix("/models") { return .json(["models": c.current.models]) }
        if path.hasSuffix("/responses") {
            c.withLock { $0.inference += 1; $0.requestBody = r.json }
            if c.current.holdInference {
                c.withLock { $0.refreshStarted = true }
                while !c.current.released { try await Task.sleep(nanoseconds: 2_000_000) }
            }
            let ctl = c.current
            if ctl.responseStatus != 200 { return .text(ctl.responseBody, status: ctl.responseStatus) }
            return .text(ctl.stream)
        }
        throw URLError(.badURL)
    }
}

private func message(_ text: String, _ extra: [String: Any] = [:]) -> [String: Any] {
    var m: [String: Any] = ["type": "message", "role": "assistant", "status": "completed", "content": [["type": "output_text", "text": text]]]
    for (k, v) in extra { m[k] = v }
    return m
}
private func itemDone(_ index: Any, _ item: Any) -> [String: Any] { ["type": "response.output_item.done", "output_index": index, "item": item] }
private func completed(_ extra: [String: Any] = [:]) -> [String: Any] {
    var r: [String: Any] = ["status": "completed", "output": [Any]()]
    for (k, v) in extra { r[k] = v }
    return ["type": "response.completed", "response": r]
}

private func read(_ events: [Any], chunk: Int? = nil, secrets: [String] = [], progress: Locked<[ChatGPTProgress]>? = nil) async throws -> String {
    let bytes = Array(sse(events).utf8)
    let chunks = chunk.map { n in stride(from: 0, to: bytes.count, by: n).map { Array(bytes[$0..<min($0 + n, bytes.count)]) } } ?? [bytes]
    return try await ChatGPTStreamReader.read(Chunks(chunks: chunks), secrets: secrets, onProgress: progress.map { p in { v in p.withLock { $0.append(v) } } })
}

private func readCode(_ events: [Any], secrets: [String] = []) async -> String {
    do { _ = try await read(events, secrets: secrets); return "none" } catch { return (error as? ChatGPTError)?.code ?? "\(error)" }
}

extension BYOS {
    @Suite struct ChatGPTStream {
        @Test(arguments: [0, 1, 2])
        func completedItemsSupplySparseTerminal(_ variant: Int) async throws {
            let terminal: [String: Any] = variant == 0 ? completed() : variant == 1 ? completed(["output": NSNull()])
                : ["type": "response.completed", "response": ["status": "completed"]]
            let text = try await read([
                ["type": "response.created", "response": ["status": "in_progress", "output": [Any]()]],
                ["type": "response.output_item.added", "output_index": 0, "item": message("", ["status": "in_progress"])],
                ["type": "response.output_text.delta", "output_index": 0, "delta": "Draft"],
                ["type": "response.output_text.done", "output_index": 0, "text": "Draft"],
                itemDone(0, message("Draft")), terminal,
            ], chunk: 7)
            #expect(text == "Draft")
        }

        @Test func populatedTerminalSnapshotIsAuthoritative() async throws {
            #expect(try await read([itemDone(0, message("Buffered draft")), completed(["output": [message("Final draft")]])]) == "Final draft")
        }

        @Test func completedItemsFollowOutputIndex() async throws {
            #expect(try await read([itemDone(2, message("Third")), itemDone(0, message("First")), itemDone(1, ["type": "reasoning", "summary": [Any]()]), completed()]) == "First\nThird")
        }

        @Test func commentaryFromAddedItemStaysExcluded() async throws {
            #expect(try await read([
                ["type": "response.output_item.added", "output_index": 0, "item": message("", ["status": "in_progress", "phase": "commentary"])],
                itemDone(0, message("Working through the draft")), itemDone(1, message("Final", ["phase": "final_answer"])), completed(),
            ]) == "Final")
        }

        @Test func partialOutputIsNeverSuccess() async {
            let tails: [[Any]] = [[], ["data: [DONE]\n\n"], [["type": "response.failed", "response": ["status": "failed"]]],
                                  [["type": "response.incomplete", "response": ["status": "incomplete"]]], [completed(["status": "incomplete"])],
                                  [completed(["incomplete_details": ["reason": "max_output_tokens"]])], [completed(["output": [String: Any]()])]]
            for tail in tails { #expect(await readCode([itemDone(0, message("Partial draft"))] + tail) == "invalid-response") }
            #expect(await readCode([["type": "response.output_text.delta", "delta": "Partial"], ["type": "response.output_text.done", "text": "Partial"], completed()]) == "invalid-response")
        }

        @Test func lateQuotaFailureIsActionable() async {
            #expect(await readCode([itemDone(0, message("Partial")), ["type": "response.failed", "response": ["error": ["code": "subscription_sharing_usage_limit_exceeded"]]]]) == "quota")
        }

        @Test func toolCallsAndRefusalsAreFatal() async {
            for type in ["function_call", "custom_tool_call", "mcp_call", "web_search_call"] {
                #expect(await readCode([itemDone(0, ["type": type]), completed(["output": [message("Draft")]])]) == "unsupported")
            }
            #expect(await readCode([itemDone(0, message("", ["content": [["type": "refusal", "refusal": "Cannot answer"]]])), completed(["output": [message("Draft")]])]) == "invalid-response")
        }

        @Test func credentialsNeverPassIncludingEscapedAndSplit() async {
            let secret = "synthetic-secret"
            let raw = "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"synthetic-\\u0073ecret\"}]}}\n\n"
            #expect(await readCode([raw, completed()], secrets: [secret]) == "invalid-response")
            let p = Locked<[ChatGPTProgress]>([])
            do {
                _ = try await read([["type": "response.output_text.delta", "output_index": 0, "delta": "synthetic-"],
                                    ["type": "response.output_text.delta", "output_index": 0, "delta": "secret"],
                                    completed(["output": [message("Other answer")]])], secrets: [secret], progress: p)
                Issue.record("expected failure")
            } catch { #expect((error as? ChatGPTError)?.code == "invalid-response") }
            #expect(p.current.map(\.outputChars) == [10])
            for event: Any in [["type": "response.reasoning_summary_text.delta", "delta": secret], completed(["output": [message(secret)]])] {
                let calls = Locked<[ChatGPTProgress]>([])
                do { _ = try await read([event], secrets: [secret], progress: calls); Issue.record("expected failure") } catch {}
                #expect(calls.current.isEmpty)
            }
        }

        @Test func invalidOutputIndexRejected() async {
            for index: Any in [-1, 0.5, 10_000, "0", NSNull()] {
                #expect(await readCode([itemDone(index, message("Draft")), completed()]) == "invalid-response", "\(index)")
            }
            #expect(await readCode([itemDone(0, message("One")), itemDone(0, message("Two")), completed()]) == "invalid-response")
        }

        @Test func boundedEventsAndText() async {
            #expect(await readCode([itemDone(0, message(String(repeating: "x", count: 2 * 1024 * 1024))), completed()]) == "invalid-response")
        }

        @Test func fragmentedUTF8EmitsMonotoneProgressWithoutDoubleCounting() async throws {
            let p = Locked<[ChatGPTProgress]>([])
            let text = try await read([
                ["type": "response.created", "response": ["status": "in_progress", "output": [Any]()]],
                ["type": "response.in_progress", "response": ["status": "in_progress"]],
                ["type": "response.output_item.added", "output_index": 0, "item": ["type": "reasoning", "summary": [Any]()]],
                ["type": "response.reasoning_summary_text.delta", "delta": "Private internal reasoning"],
                ["type": "response.output_item.added", "output_index": 1, "item": message("", ["status": "in_progress"])],
                ["type": "response.output_text.delta", "output_index": 1, "content_index": 0, "delta": "Hi "],
                ["type": "response.output_text.delta", "output_index": 1, "content_index": 0, "delta": "🙂"],
                itemDone(1, message("Hi 🙂")), completed(["output": [["type": "reasoning", "summary": [Any]()], message("Hi 🙂")]]),
                ["type": "response.output_text.delta", "output_index": 1, "delta": "Ignored after completion"],
            ], chunk: 1, progress: p)
            #expect(text == "Hi 🙂")
            let want: [(String, Int)] = [("starting", 0), ("starting", 0), ("generating", 0), ("generating", 0), ("receiving", 3), ("receiving", 5), ("receiving", 5), ("receiving", 5)]
            #expect(p.current == want.map { ChatGPTProgress(phase: $0.0, outputChars: $0.1) })
        }

        @Test func observedPartsCountEachContentIndexOnce() async throws {
            let p = Locked<[ChatGPTProgress]>([])
            let multi = message("", ["content": [["type": "output_text", "text": "One"], ["type": "output_text", "text": "Two!"]]])
            #expect(try await read([
                ["type": "response.output_text.delta", "output_index": 0, "content_index": 0, "delta": "One"],
                ["type": "response.output_text.delta", "output_index": 0, "content_index": 1, "delta": "Two"],
                itemDone(0, multi), itemDone(1, message("More")), completed(),
            ], progress: p) == "One\nTwo!\nMore")
            #expect(p.current.map(\.outputChars) == [3, 6, 7, 11, 11])
        }

        @Test func progressNeverRegresses() async throws {
            let p = Locked<[ChatGPTProgress]>([])
            #expect(try await read([itemDone(0, message("Long draft")), ["type": "response.in_progress"],
                                    ["type": "response.output_item.added", "output_index": 1, "item": ["type": "reasoning"]],
                                    completed(["output": [message("Final")]])], progress: p) == "Final")
            #expect(p.current == Array(repeating: ChatGPTProgress(phase: "receiving", outputChars: 10), count: 4))
        }

        @Test func partialProgressCannotHideMalformedOrFailedStreams() async {
            let tails: [Any] = ["data: malformed\n\n", ["type": "response.failed", "response": ["error": ["code": "rate_limit_exceeded"]]],
                                ["type": "response.incomplete", "response": ["status": "incomplete"]]]
            for tail in tails {
                let p = Locked<[ChatGPTProgress]>([])
                do {
                    _ = try await read([["type": "response.output_text.delta", "output_index": 0, "delta": "Draft"], tail, completed(["output": [message("Final")]])], progress: p)
                    Issue.record("expected failure")
                } catch {}
                #expect(p.current == [ChatGPTProgress(phase: "receiving", outputChars: 5)])
            }
        }

        @Test func cancellationInsideTheObserverStopsEverything() async throws {
            let p = Locked<[ChatGPTProgress]>([])
            let bytes = Array(sse([["type": "response.created"], itemDone(0, message("Draft")), completed()]).utf8)
            let task = Locked<Task<String, Error>?>(nil)
            let t = Task<String, Error> {
                try await ChatGPTStreamReader.read(Chunks(chunks: [bytes]), secrets: []) { v in
                    p.withLock { $0.append(v) }
                    task.current?.cancel()
                }
            }
            task.withLock { $0 = t }
            do { _ = try await t.value } catch { #expect((error as? ChatGPTError)?.code == "canceled") }
            #expect(p.current.count <= 1)
        }
    }

    @Suite struct ChatGPTClientLifecycle {
        @Test func nativeFlowPersistsRegistrationListsModelsAndAcceptsOnlyCompletedDrafts() async throws {
            let f = GPTFixture()
            #expect(try await f.client.status() == ChatGPTStatus(connected: false, planEnabled: false, account: nil))
            let status = try await f.client.signIn(accountId: nil, enablePlan: true, openBrowser: f.open)
            #expect(status.connected && status.planEnabled)
            let url = try #require(f.authorization.current)
            #expect(url.hasPrefix("https://auth.openai.com/api/accounts/authorize?"))
            #expect(queryItems(url).map(\.0) == ["client_id", "ext_agent_host_id", "response_type", "redirect_uri", "scope", "resource", "state", "nonce",
                                                 "code_challenge_method", "code_challenge", "agent_name_hint", "prompt"])
            let a = f.auth
            #expect(a["client_id"] == "dynamic_agent_client" && a["response_type"] == "code" && a["resource"] == "https://api.openai.com/v1")
            #expect(a["scope"] == "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct")
            #expect(a["prompt"] == "consent" && a["agent_name_hint"] == "Étude" && a["code_challenge_method"] == "S256")
            #expect(a["ext_agent_host_id"]?.hasPrefix("urn:uuid:") == true)
            #expect(a["redirect_uri"]?.range(of: #"^http://127\.0\.0\.1:\d+/auth/callback$"#, options: .regularExpression) != nil)
            #expect(a["state"]?.count == 43 && a["nonce"]?.count == 43)
            try await waitUntil { f.c.current.callbackStatus != nil }
            #expect(f.c.current.callbackStatus == 200 && f.c.current.callbackText.contains("Authorization received"))
            #expect(try await f.makeClient().status() == status)
            #expect(try await f.client.listModels() == [BYOSModel(id: "test-model", name: "Test model")])
            let p = Locked<[ChatGPTProgress]>([])
            #expect(try await f.client.generate(model: "test-model", input: "Draft", instructions: "JSON only") { v in p.withLock { $0.append(v) } } == "{\"draft\":true}")
            #expect(p.current == [ChatGPTProgress(phase: "receiving", outputChars: 14)])
            let body = f.c.current.requestBody
            #expect(JS.bool(body["store"]) == false && JS.bool(body["stream"]) == true && body["instructions"] as? String == "JSON only")
            #expect(body["input"] as? [[String: AnyHashable]] == [["role": "user", "content": [["type": "input_text", "text": "Draft"]] as AnyHashable]])
            let resp = try #require(f.stub.requests("/responses").first)
            #expect(resp.header("Authorization") == "Bearer first-access" && resp.header("Accept") == "text/event-stream")
            #expect(!"\(status)".contains("first-access"))
        }

        @Test func concurrentCallersSpendOneRotatingGrant() async throws {
            let f = GPTFixture()
            _ = try await f.client.signIn(accountId: nil, enablePlan: false, openBrowser: f.open)
            f.advance()
            f.c.withLock { $0.holdRefresh = true }
            async let one = f.client.listModels()
            try await f.waitStarted()
            async let two = f.client.listModels()
            f.release()
            _ = try await (one, two)
            #expect(f.c.current.refreshes == 1)
            #expect(f.saved!.contains("rotated-refresh") && !f.saved!.contains("first-refresh"))
        }

        @Test func cancelingOneWaiterKeepsTheRotationForAnother() async throws {
            let f = GPTFixture()
            _ = try await f.client.signIn(accountId: nil, enablePlan: false, openBrowser: f.open)
            f.advance()
            f.c.withLock { $0.holdRefresh = true }
            let one = Task { try await f.client.listModels() }
            try await f.waitStarted()
            let two = Task { try await f.client.listModels() }
            one.cancel()
            f.release()
            await expectError("canceled") { try await one.value }
            _ = try await two.value
            #expect(f.c.current.refreshes == 1 && f.saved!.contains("rotated-refresh"))
        }

        @Test func disconnectWaitsForRotationRevokesAndCannotResurrect() async throws {
            let f = GPTFixture()
            _ = try await f.client.signIn(accountId: nil, enablePlan: false, openBrowser: f.open)
            f.advance()
            f.c.withLock { $0.holdRefresh = true }
            let op = Task { try await f.client.listModels() }
            try await f.waitStarted()
            let disconnect = Task { try await f.client.disconnect() }
            try await Task.sleep(nanoseconds: 20_000_000)
            f.release()
            await expectError("canceled") { try await op.value }
            #expect(try await disconnect.value == true)
            #expect(try await f.client.status().connected == false)
            #expect(!f.saved!.contains("rotated-refresh"))
            let revoke = try #require(f.stub.requests("/revoke").first)
            #expect(revoke.form == ["token": "rotated-refresh", "token_type_hint": "refresh_token", "client_id": "oaiapp_lifecycle"])
            let accounts = try await f.client.accounts()
            #expect(accounts.count == 1 && accounts[0].connected == false)
        }

        @Test(arguments: ["invalid_grant", "server_error", "missing-replacement"])
        func refreshRecovery(_ kind: String) async throws {
            let f = GPTFixture()
            _ = try await f.client.signIn(accountId: nil, enablePlan: false, openBrowser: f.open)
            f.advance()
            f.c.withLock { $0.refreshError = kind == "missing-replacement" ? "" : kind; $0.omitReplacement = kind == "missing-replacement" }
            await expectError(kind == "server_error" ? "unavailable" : "reconnect-required") { try await f.client.listModels() }
            #expect(try await f.client.status().connected == (kind == "server_error"))
            #expect(try await f.client.accounts().count == 1)
            let refresh = try #require(f.stub.requests("/token").last)
            #expect(refresh.formPairs.map(\.0) == ["grant_type", "client_id", "refresh_token", "resource"])
        }

        @Test func unconfirmedRevocationClearsTokensAndReconnectReusesClientAndHost() async throws {
            let f = GPTFixture()
            let first = try await f.client.signIn(accountId: nil, enablePlan: false, openBrowser: f.open)
            let host = f.auth["ext_agent_host_id"]
            f.c.withLock { $0.revokeFailure = true }
            #expect(try await f.client.disconnect() == false)
            _ = try await f.client.signIn(accountId: first.account!.id, enablePlan: false, openBrowser: f.open)
            #expect(f.auth["client_id"] == "oaiapp_lifecycle" && f.auth["ext_agent_host_id"] == host)
            #expect(f.auth["agent_name_hint"] == nil && f.auth["id_token_hint"] == nil)
        }

        @Test func failedExchangeKeepsTheIssuedRegistration() async throws {
            let f = GPTFixture()
            f.c.withLock { $0.authFailure = true }
            await expectError("auth-failed") { try await f.client.signIn(accountId: nil, enablePlan: false, openBrowser: f.open) }
            let accounts = try await f.client.accounts()
            #expect(accounts.count == 1 && accounts[0].connected == false)
            f.c.withLock { $0.authFailure = false }
            _ = try await f.client.signIn(accountId: accounts[0].id, enablePlan: false, openBrowser: f.open)
            #expect(f.auth["client_id"] == "oaiapp_lifecycle")
        }

        @Test func registrationsWithTheSameEmailStaySeparate() async throws {
            let f = GPTFixture()
            let first = try await f.client.signIn(accountId: nil, enablePlan: false, openBrowser: f.open)
            f.c.withLock { $0.callbackClient = "oaiapp_second"; $0.subject = "subject-b" }
            let second = try await f.client.signIn(accountId: nil, enablePlan: false, openBrowser: f.open)
            #expect(first.account!.id != second.account!.id && first.account!.label != second.account!.label)
            #expect(try await f.client.accounts().count == 2)
            #expect(try await f.client.selectAccount(first.account!.id).account?.id == first.account!.id)
        }

        @Test func storeFailureIsRedactedAndNothingIsExchanged() async throws {
            let f = GPTFixture()
            f.store.failWrites.withLock { $0 = true }
            do { _ = try await f.client.signIn(accountId: nil, enablePlan: false, openBrowser: f.open) } catch let e as ChatGPTError {
                #expect(e.code == "storage-unavailable" && !e.message.contains("synthetic"))
            }
            #expect(f.saved == nil && f.c.current.exchanges == 0)
        }

        @Test func cancelingPendingAuthorizationClosesListener() async throws {
            let f = GPTFixture()
            f.c.withLock { $0.holdOpen = true }
            let t = Task { try await f.client.signIn(accountId: nil, enablePlan: false, openBrowser: f.open) }
            try await waitUntil { f.authorization.current != nil }
            let redirect = f.auth["redirect_uri"]!
            t.cancel()
            await expectError("canceled") { try await t.value }
            await #expect(throws: (any Error).self) { _ = try await realGET(redirect) }
            #expect(try await f.client.status().connected == false)
        }

        @Test func lifecycleChangeRejectsACompletedOldRequest() async throws {
            let f = GPTFixture()
            _ = try await f.client.signIn(accountId: nil, enablePlan: false, openBrowser: f.open)
            f.c.withLock { $0.holdInference = true }
            let out = Task { try await f.client.generate(model: "test-model", input: "Draft", instructions: nil, onProgress: nil) }
            try await f.waitStarted()
            try await f.bumpRevision()
            f.release()
            await expectError("canceled") { try await out.value }
        }

        @Test func lifecycleChangePreventsPendingAuthorizationFromActivating() async throws {
            let f = GPTFixture()
            f.c.withLock { $0.holdOpen = true }
            let pending = Task { try await f.client.signIn(accountId: nil, enablePlan: false, openBrowser: f.open) }
            try await waitUntil { f.authorization.current != nil }
            try await f.bumpRevision()
            let q = f.auth
            _ = try await realGET("\(q["redirect_uri"]!)?state=\(q["state"]!)&code=fake-code&client_id=oaiapp_lifecycle")
            await expectError("canceled") { try await pending.value }
            #expect(try await f.client.status().connected == false && f.c.current.exchanges == 0)
        }
    }

    @Suite struct ChatGPTSecurity {
        @Test(arguments: ["nonce", "issuer", "audience", "expiration", "missing subject"])
        func rejectsSignedIdTokenWithInvalidClaim(_ name: String) async throws {
            let f = GPTFixture(rsa: true)
            try #require(f.rs != nil)
            #expect(f.rs!.n.count == 256)
            let claims: [String: Any] = switch name {
            case "nonce": ["nonce": "different-nonce"]
            case "issuer": ["iss": "https://attacker.example"]
            case "audience": ["aud": "oaiapp_other"]
            case "expiration": ["exp": 1]
            default: ["sub": ""]
            }
            f.c.withLock { $0.claims = claims; $0.callbackClient = "oaiapp_security_test" }
            await expectError("auth-failed") { try await f.client.signIn(accountId: nil, enablePlan: false, openBrowser: f.open) }
            #expect(f.c.current.exchanges == 1)
            #expect(try await f.client.status().connected == false)
            #expect(f.saved?.contains("first-access") != true)
        }

        @Test func rejectsUnknownKeyAndForeignJWKS() async throws {
            let f = GPTFixture(rsa: true)
            f.c.withLock { $0.unknownKey = true }
            await expectError("auth-failed") { try await f.client.signIn(accountId: nil, enablePlan: false, openBrowser: f.open) }
            #expect(f.c.current.exchanges == 1)
            f.c.withLock { $0.unknownKey = false; $0.discoveryJwks = "https://attacker.example/jwks.json" }
            await expectError("auth-failed") { try await f.client.signIn(accountId: nil, enablePlan: false, openBrowser: f.open) }
            #expect(!f.stub.recorded.contains { $0.url.absoluteString.contains("attacker.example") })
            #expect(try await f.client.status().connected == false)
        }

        @Test func rejectsAnInvalidSignature() async throws {
            let f = GPTFixture(rsa: true)
            f.c.withLock { $0.badSignature = true }
            await expectError("auth-failed") { try await f.client.signIn(accountId: nil, enablePlan: false, openBrowser: f.open) }
            #expect(f.c.current.exchanges == 1)
            #expect(try await f.client.status().connected == false)
        }

        @Test func acceptsAValidRS256Token() async throws {
            let f = GPTFixture(rsa: true)
            #expect(try await f.client.signIn(accountId: nil, enablePlan: true, openBrowser: f.open).planEnabled)
        }

        @Test func modelPickerListsOnlyListedModelsInOrder() async throws {
            let f = GPTFixture()
            _ = try await f.client.signIn(accountId: nil, enablePlan: false, openBrowser: f.open)
            f.c.withLock {
                $0.models = [["slug": "hidden", "visibility": "hide"], ["slug": "unclassified"], ["slug": "internal", "visibility": "internal"],
                             ["slug": "second", "display_name": "Second", "visibility": "list"], ["slug": "first", "display_name": "First", "visibility": "list"]]
            }
            #expect(try await f.client.listModels() == [BYOSModel(id: "second", name: "Second"), BYOSModel(id: "first", name: "First")])
            let r = try #require(f.stub.requests("/models").last)
            #expect(r.url.absoluteString == "https://api.openai.com/v1/models" && r.header("Authorization") == "Bearer first-access")
        }

        @Test func returningSignInRejectsAnotherClientOrSubject() async throws {
            let f = GPTFixture()
            _ = try await f.client.signIn(accountId: nil, enablePlan: false, openBrowser: f.open)
            let before = f.saved
            let id = try await f.client.status().account!.id
            f.c.withLock { $0.callbackClient = "oaiapp_other" }
            await expectError("auth-failed") { try await f.client.signIn(accountId: id, enablePlan: false, openBrowser: f.open) }
            #expect(f.c.current.exchanges == 1 && f.saved == before)
            f.c.withLock { $0.callbackClient = "oaiapp_lifecycle"; $0.subject = "another-subject" }
            await expectError("auth-failed") { try await f.client.signIn(accountId: id, enablePlan: false, openBrowser: f.open) }
            #expect(f.saved == before, "\(before ?? "")\n\(f.saved ?? "")")
        }

        @Test(arguments: ["missing state", "wrong state", "duplicate state", "missing registration client", "placeholder registration client",
                          "denied consent with code present", "wrong path"])
        func rejectsBadCallbacksBeforeExchange(_ name: String) async throws {
            let f = GPTFixture()
            let mutate: @Sendable ([(String, String)]) -> [(String, String)] = { items in
                switch name {
                case "missing state": items.filter { $0.0 != "state" }
                case "wrong state": items.map { $0.0 == "state" ? ("state", "not-the-issued-state") : $0 }
                case "duplicate state": items + items.filter { $0.0 == "state" }
                case "missing registration client": items.filter { $0.0 != "client_id" }
                case "placeholder registration client": items.map { $0.0 == "client_id" ? ("client_id", "dynamic_agent_client") : $0 }
                case "denied consent with code present": items + [("error", "access_denied")]
                default: items
                }
            }
            f.c.withLock { $0.callbackMutation = mutate; $0.holdOpen = name == "wrong path" }
            let t = Task { try await f.client.signIn(accountId: nil, enablePlan: false, openBrowser: f.open) }
            if name == "wrong path" {
                try await waitUntil { f.authorization.current != nil }
                let base = f.auth["redirect_uri"]!.replacingOccurrences(of: "/auth/callback", with: "")
                #expect(try await realGET("\(base)/auth/other?state=\(f.auth["state"]!)&code=c&client_id=oaiapp_lifecycle").0 == 404)
                #expect(try await realGET("\(base)/auth%2Fcallback?state=\(f.auth["state"]!)&code=c&client_id=oaiapp_lifecycle").0 == 404)
                t.cancel()
            }
            do { _ = try await t.value; Issue.record("expected failure") } catch {}
            #expect(f.c.current.exchanges == 0)
            #expect(try await f.client.status().connected == false)
        }

        @Test func identityOnlySignInCannotGenerate() async throws {
            let f = GPTFixture()
            f.c.withLock {
                $0.scope = "openid email profile"
                $0.callbackMutation = { $0 + [("scope", "chatgpt.tokens.use.direct")] }
            }
            _ = try await f.client.signIn(accountId: nil, enablePlan: false, openBrowser: f.open)
            let s = try await f.client.status()
            #expect(s.connected && !s.planEnabled)
            await expectError("consent-required") { try await f.client.generate(model: "test-model", input: "Synthetic prompt", instructions: nil, onProgress: nil) }
            #expect(f.stub.requests("/responses").isEmpty)
        }

        @Test(arguments: ["", "data: [DONE]\n\n",
                          "data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"subscription_sharing_usage_limit_exceeded\",\"message\":\"first-access\"}}}\n\n"])
        func partialOutputIsNotSuccess(_ suffix: String) async throws {
            let f = GPTFixture()
            _ = try await f.client.signIn(accountId: nil, enablePlan: false, openBrowser: f.open)
            f.c.withLock { $0.stream = "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"Partial draft\"}\n\n" + suffix }
            do { _ = try await f.client.generate(model: "test-model", input: "x", instructions: nil, onProgress: nil); Issue.record("expected failure") } catch {
                #expect(!"\(error)".contains("first-access"))
            }
        }

        @Test func providerErrorBodiesAreNotDisclosed() async throws {
            let f = GPTFixture()
            _ = try await f.client.signIn(accountId: nil, enablePlan: false, openBrowser: f.open)
            f.c.withLock { $0.responseStatus = 403; $0.responseBody = "{\"detail\":\"first-access first-refresh private prompt\"}" }
            do { _ = try await f.client.generate(model: "test-model", input: "x", instructions: nil, onProgress: nil) } catch let e as ChatGPTError {
                #expect(e.code == "unsupported")
                #expect(!e.message.contains("first-access") && !e.message.contains("private prompt"))
            }
        }

        @Test func jwtVerifierRejectsTamperingAndShortRSAKeys() throws {
            let es = ES256Signer(kid: "k")
            let now = Date().timeIntervalSince1970 * 1000
            let claims: [String: Any] = ["iss": "https://auth.openai.com", "aud": ["x", "client"], "sub": "s", "iat": Int(now / 1000), "exp": Int(now / 1000) + 60]
            let good = es.sign(claims)
            #expect(throws: Never.self) { try JWT.verify(good, jwks: [es.jwk], issuer: "https://auth.openai.com", audience: "client", nowMs: now) }
            var parts = good.split(separator: ".").map(String.init)
            parts[1] = JS.data(claims.merging(["sub": "other"]) { $1 }).base64URL
            #expect(throws: JWT.Invalid.self) { try JWT.verify(parts.joined(separator: "."), jwks: [es.jwk], issuer: "https://auth.openai.com", audience: "client", nowMs: now) }
            #expect(throws: JWT.Invalid.self) { try JWT.verify(es.sign(claims.merging(["nbf": Int(now / 1000) + 100]) { $1 }), jwks: [es.jwk], issuer: "https://auth.openai.com", audience: "client", nowMs: now) }
            let noneHeader = JS.data(["alg": "none"]).base64URL
            #expect(throws: JWT.Invalid.self) { try JWT.verify("\(noneHeader).\(parts[1]).", jwks: [es.jwk], issuer: "https://auth.openai.com", audience: "client", nowMs: now) }
            var wrongUse = es.jwk
            wrongUse["use"] = "enc"
            #expect(throws: JWT.Invalid.self) { try JWT.verify(good, jwks: [wrongUse], issuer: "https://auth.openai.com", audience: "client", nowMs: now) }
        }
    }
}
