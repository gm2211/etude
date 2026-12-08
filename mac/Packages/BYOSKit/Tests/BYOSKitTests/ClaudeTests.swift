import Foundation
import Network
import Testing
@testable import BYOSKit

private final class ClaudeFixture: @unchecked Sendable {
    let clock = Clock()
    let store = InMemorySecretStore()
    let tokenBodies = Locked<[[String: Any]]>([])
    let api = Locked<[Recorded]>([])
    let tokenStatus = Locked(200)
    let rejectNext = Locked(0)
    let models = Locked<[[String: Any]]>([["id": "claude-sonnet-5-5", "display_name": "Claude Sonnet 5.5"], ["id": "claude-haiku-4-5"]])
    let sse = Locked(BYOSKitTests.sse([
        "event: x\n", ["type": "message_start"], ["type": "content_block_delta", "delta": ["type": "thinking_delta", "thinking": "hmm"]],
        ["type": "content_block_delta", "delta": ["type": "text_delta", "text": "Hello "]],
        ["type": "content_block_delta", "delta": ["type": "text_delta", "text": "world"]], ["type": "message_stop"],
    ]))
    let authorization = Locked<String?>(nil)
    let callbackStatus = Locked<Int?>(nil)
    var stub: Stub!
    var client: ClaudeClient!

    /// `callback` decides what the fake browser sends back to the loopback redirect (nil: do nothing).
    init(port: UInt16 = 0, callback: (@Sendable (_ redirect: String, _ state: String) -> String?)? = { r, s in "\(r)?code=fake-code&state=\(s)" }) {
        stub = Stub { [unowned self] r in
            if r.url.absoluteString == ClaudeOAuth.tokenURL {
                let n = tokenBodies.withLock { $0.append(r.json); return $0.count }
                if tokenStatus.current != 200 { return .json(["error": "invalid_grant"], status: tokenStatus.current) }
                return .json(["access_token": "access-\(n)", "refresh_token": "refresh-\(n)", "expires_in": 3600, "account": ["email_address": "me@example.test"]])
            }
            api.withLock { $0.append(r) }
            if rejectNext.withLock({ n -> Bool in if n > 0 { n -= 1; return true }; return false }) { return .json(["error": "expired"], status: 401) }
            if r.path.hasSuffix("/models") { return .json(["data": models.current, "has_more": false]) }
            if r.path.hasSuffix("/messages") { return .text(sse.current) }
            throw URLError(.badURL)
        }
        let authorization = self.authorization, callbackStatus = self.callbackStatus
        client = ClaudeClient(appName: "Étude", store: store, http: HTTP(session: stub.session), nowMs: clock.nowMs, loopbackPort: port, signInTimeout: 20)
        self.open = { url in
            authorization.withLock { $0 = url }
            guard let callback else { return }
            let q = query(url)
            // The redirect says localhost; the fake browser calls 127.0.0.1 (as the TS tests do).
            let redirect = q["redirect_uri"]!.replacingOccurrences(of: "localhost", with: "127.0.0.1")
            guard let target = callback(redirect, q["state"]!) else { return }
            Task { if let (status, _) = try? await realGET(target) { callbackStatus.withLock { $0 = status } } }
        }
    }

    var open: @Sendable (String) -> Void = { _ in }
    var auth: [String: String] { query(authorization.current ?? "") }
}

extension BYOS {
    @Suite struct ClaudeSubscription {
        @Test func loopbackSignInUsesLocalhostRedirectPKCEScopesAndExchanges() async throws {
            let f = ClaudeFixture()
            #expect(try await f.client.status().connected == false)
            let s = try await f.client.signIn(openBrowser: f.open)
            #expect(s.connected && s.label == "me@example.test")
            let url = try #require(f.authorization.current)
            #expect(url.hasPrefix("https://claude.com/cai/oauth/authorize?"))
            #expect(queryItems(url).map(\.0) == ["code", "client_id", "response_type", "redirect_uri", "scope", "code_challenge", "code_challenge_method", "state"])
            let a = f.auth
            #expect(a["code"] == "true" && a["client_id"] == ClaudeOAuth.clientID && a["response_type"] == "code")
            #expect(a["scope"] == "user:profile user:inference" && a["code_challenge_method"] == "S256")
            #expect(a["redirect_uri"]?.range(of: #"^http://localhost:\d+/callback$"#, options: .regularExpression) != nil)
            let body = f.tokenBodies.current[0]
            #expect(Set(body.keys) == ["grant_type", "code", "state", "client_id", "redirect_uri", "code_verifier"])
            #expect(body["grant_type"] as? String == "authorization_code" && body["code"] as? String == "fake-code")
            #expect(body["redirect_uri"] as? String == a["redirect_uri"] && body["state"] as? String == a["state"])
            #expect(Crypto.s256(body["code_verifier"] as! String) == a["code_challenge"])
            #expect(f.callbackStatus.current == 200)
            #expect(try await f.store.get(ClaudeClient.recordKey)?.contains("access-1") == true)
        }

        @Test func loopbackRejectsWrongStateAndIgnoresOtherPaths() async throws {
            let f = ClaudeFixture(callback: { r, _ in "\(r)?code=x&state=wrong" })
            await expectError("auth-failed") { try await f.client.signIn(openBrowser: f.open) }
            try await waitUntil { f.callbackStatus.current != nil }
            #expect(f.callbackStatus.current == 400)
            #expect(f.tokenBodies.current.isEmpty)
        }

        @Test func callbackPageCarriesTheAppNameAndListenerClosesAfterward() async throws {
            let page = Locked<String?>(nil), redirect = Locked<String?>(nil)
            let f = ClaudeFixture(callback: nil)
            let t = Task { try await f.client.signIn(openBrowser: f.open) }
            try await waitUntil { f.authorization.current != nil }
            let r = f.auth["redirect_uri"]!.replacingOccurrences(of: "localhost", with: "127.0.0.1")
            redirect.withLock { $0 = r }
            let base = String(r.dropLast("/callback".count))
            #expect(try await realGET("\(base)/favicon.ico").0 == 404)
            let (status, html) = try await realGET("\(r)?code=c&state=\(f.auth["state"]!)")
            page.withLock { $0 = html }
            #expect(status == 200)
            #expect(html.contains("Étude") && html.contains("Signed in to Claude"))
            _ = try await t.value
            await #expect(throws: (any Error).self) { _ = try await realGET(r) }
        }

        @Test func busyPortReportsPortInUse() async throws {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            let blocker = try NWListener(using: params)
            let ready = OneShot<UInt16>()
            blocker.stateUpdateHandler = { if case .ready = $0 { ready.resolve(.success(blocker.port!.rawValue)) } }
            blocker.newConnectionHandler = { $0.cancel() }
            blocker.start(queue: .global())
            defer { blocker.cancel() }
            let port = try await ready.value(onCancel: { CancellationError() })
            let f = ClaudeFixture(port: port)
            await expectError("port-in-use") { try await f.client.signIn(openBrowser: f.open) }
        }

        @Test func aSecondBindOnTheSamePortIsReportedAsInUse() async throws {
            let first = LoopbackServer { _ in (.text(200, "first"), nil) }
            defer { first.stop() }
            let port = try await first.listen(host: "127.0.0.1", port: 0)
            let second = LoopbackServer { _ in (.text(200, "second"), nil) }
            defer { second.stop() }
            do { _ = try await second.listen(host: "127.0.0.1", port: port); Issue.record("expected a bind failure") } catch let e as LoopbackServer.BindFailed {
                #expect(e.inUse)
            }
            #expect(try await realGET("http://127.0.0.1:\(port)/x").1 == "first")
        }

        @Test func onlyLoopbackPeersAreAccepted() {
            #expect(LoopbackServer.isLoopback(.hostPort(host: "127.0.0.1", port: 1)))
            #expect(LoopbackServer.isLoopback(.hostPort(host: "::1", port: 1)))
            #expect(LoopbackServer.isLoopback(.hostPort(host: "::ffff:127.0.0.1", port: 1)))
            #expect(!LoopbackServer.isLoopback(.hostPort(host: "192.168.1.20", port: 1)))
            #expect(!LoopbackServer.isLoopback(.hostPort(host: "fe80::1", port: 1)))
            #expect(!LoopbackServer.isLoopback(.hostPort(host: "localhost", port: 1)))
        }

        @Test func cancelingSignInClosesTheListener() async throws {
            let f = ClaudeFixture(callback: nil)
            let t = Task { try await f.client.signIn(openBrowser: f.open) }
            try await waitUntil { f.authorization.current != nil }
            let r = f.auth["redirect_uri"]!.replacingOccurrences(of: "localhost", with: "127.0.0.1")
            t.cancel()
            do { _ = try await t.value; Issue.record("expected canceled") } catch { #expect((error as? ClaudeError)?.code == "canceled") }
            await #expect(throws: (any Error).self) { _ = try await realGET("\(r)?code=c&state=\(f.auth["state"]!)") }
            #expect(f.tokenBodies.current.isEmpty)
        }

        @Test func pasteSignInAcceptsCodeHashStateAndBareCode() async throws {
            let f = ClaudeFixture()
            let url = f.client.beginPasteSignIn()
            let q = query(url)
            #expect(q["redirect_uri"] == "https://platform.claude.com/oauth/code/callback")
            await expectError("auth-failed") { try await f.client.completePasteSignIn("abc#other") }
            #expect(f.tokenBodies.current.isEmpty)
            #expect(try await f.client.completePasteSignIn("abc#\(q["state"]!)").connected)
            #expect(f.tokenBodies.current[0]["code"] as? String == "abc")
            #expect(f.tokenBodies.current[0]["redirect_uri"] as? String == "https://platform.claude.com/oauth/code/callback")
            _ = f.client.beginPasteSignIn()
            #expect(try await f.client.completePasteSignIn("  bare-code ").connected)
            #expect(f.tokenBodies.current[1]["code"] as? String == "bare-code")
            await expectError("auth-failed") { try await f.client.completePasteSignIn("x") }   // no flow in progress
        }

        @Test func pastedCodeParsing() {
            #expect(ClaudeOAuth.parsePastedCode("abc#st", expectedState: "st") == "abc")
            #expect(ClaudeOAuth.parsePastedCode(" abc ", expectedState: "st") == "abc")
            #expect(ClaudeOAuth.parsePastedCode("abc#other", expectedState: "st") == nil)
            #expect(ClaudeOAuth.parsePastedCode("a b#st", expectedState: "st") == nil)
            #expect(ClaudeOAuth.parsePastedCode("#st", expectedState: "st") == nil)
            #expect(ClaudeOAuth.parsePastedCode(String(repeating: "x", count: 4097), expectedState: "st") == nil)
        }

        @Test func generateSendsBearerBetaAndSystemPrefixAndStreams() async throws {
            let f = ClaudeFixture()
            _ = try await f.client.signIn(openBrowser: f.open)
            let parts = Locked<[String]>([])
            let text = try await f.client.generate(model: "claude-sonnet-5-5", input: "hi", instructions: "be brief", maxTokens: 300) { d in parts.withLock { $0.append(d) } }
            #expect(text == "Hello world" && parts.current == ["Hello ", "world"])
            let req = try #require(f.api.current.first { $0.path.hasSuffix("/messages") })
            #expect(req.url.absoluteString == "https://api.anthropic.com/v1/messages")
            #expect(req.header("Authorization") == "Bearer access-1")
            #expect(req.header("anthropic-beta") == "oauth-2025-04-20,claude-code-20250219")
            #expect(req.header("anthropic-version") == "2023-06-01")
            #expect(req.header("x-api-key") == nil)
            let system = req.json["system"] as? [[String: String]]
            #expect(system == [["type": "text", "text": "You are Claude Code, Anthropic's official CLI for Claude."], ["type": "text", "text": "be brief"]])
            #expect(JS.number(req.json["max_tokens"]) == 4096)
            #expect(req.json["output_config"] as? [String: String] == ["effort": "low"])
            #expect(req.json["messages"] as? [[String: String]] == [["role": "user", "content": "hi"]])
            _ = try await f.client.generate(model: "claude-haiku-4-5", input: "hi", instructions: nil, maxTokens: 300, onText: nil)
            let older = f.api.current.filter { $0.path.hasSuffix("/messages") }[1].json
            #expect(JS.number(older["max_tokens"]) == 300 && older["output_config"] == nil)
            #expect((older["system"] as? [Any])?.count == 1)
        }

        @Test func streamWithoutMessageStopIsInvalid() async throws {
            let f = ClaudeFixture()
            _ = try await f.client.signIn(openBrowser: f.open)
            f.sse.withLock { $0 = BYOSKitTests.sse([["type": "content_block_delta", "delta": ["type": "text_delta", "text": "Partial"]]]) }
            await expectError("invalid-response") { try await f.client.generate(model: "claude-sonnet-5-5", input: "hi", instructions: nil, maxTokens: nil, onText: nil) }
            f.sse.withLock { $0 = BYOSKitTests.sse([["type": "error", "error": ["message": "secret"]]]) }
            await expectError("unavailable") { try await f.client.generate(model: "claude-sonnet-5-5", input: "hi", instructions: nil, maxTokens: nil, onText: nil) }
        }

        @Test func thinksByDefault() {
            for m in ["claude-sonnet-5-5", "claude-opus-5-5", "claude-fable-5-1"] { #expect(ClaudeClient.thinksByDefault(m), "\(m)") }
            for m in ["claude-opus-4-8", "claude-haiku-4-5", "claude-3-5-sonnet-20241022", "gpt-5"] { #expect(!ClaudeClient.thinksByDefault(m), "\(m)") }
        }

        @Test func listModelsReadsTheLiveListWithSubscriptionHeaders() async throws {
            let f = ClaudeFixture()
            _ = try await f.client.signIn(openBrowser: f.open)
            #expect(try await f.client.listModels() == [BYOSModel(id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5"), BYOSModel(id: "claude-haiku-4-5", name: "claude-haiku-4-5")])
            let r = f.api.current.last!
            #expect(r.url.absoluteString == "https://api.anthropic.com/v1/models?limit=100")
            #expect(r.header("anthropic-beta") == ClaudeOAuth.beta && r.header("Authorization") == "Bearer access-1")
        }

        @Test func expiredTokenRefreshesWithRotatedGrantAndRejectedRefreshSignsOut() async throws {
            let f = ClaudeFixture()
            _ = try await f.client.signIn(openBrowser: f.open)
            f.clock.advance(3_600_000)
            _ = try await f.client.listModels()
            let body = f.tokenBodies.current[1]
            #expect(Set(body.keys) == ["grant_type", "refresh_token", "client_id"])
            #expect(body["grant_type"] as? String == "refresh_token" && body["refresh_token"] as? String == "refresh-1" && body["client_id"] as? String == ClaudeOAuth.clientID)
            #expect(f.api.current.last?.header("Authorization") == "Bearer access-2")
            f.clock.advance(3_600_000)
            f.tokenStatus.withLock { $0 = 400 }
            await expectError("reconnect-required") { try await f.client.listModels() }
            #expect(try await f.client.status().connected == false)
        }

        @Test func a401ForcesOneRefreshAndOneRetry() async throws {
            let f = ClaudeFixture()
            _ = try await f.client.signIn(openBrowser: f.open)
            f.rejectNext.withLock { $0 = 1 }
            #expect(try await f.client.generate(model: "claude-sonnet-4-5", input: "hi", instructions: nil, maxTokens: nil, onText: nil) == "Hello world")
            #expect(f.tokenBodies.current.count == 2 && f.tokenBodies.current[1]["grant_type"] as? String == "refresh_token")
            #expect(f.api.current.map { $0.header("Authorization") } == ["Bearer access-1", "Bearer access-2"])
            f.rejectNext.withLock { $0 = 1 }
            #expect(try await f.client.listModels().count == 2)
            #expect(f.tokenBodies.current.count == 3)
            f.rejectNext.withLock { $0 = 2 }
            await expectError("reconnect-required") { try await f.client.listModels() }
            #expect(f.tokenBodies.current.count == 4)
        }

        @Test func a401ThenRejectedRefreshClearsTokens() async throws {
            let f = ClaudeFixture()
            _ = try await f.client.signIn(openBrowser: f.open)
            f.rejectNext.withLock { $0 = 5 }
            f.tokenStatus.withLock { $0 = 401 }
            await expectError("reconnect-required") { try await f.client.generate(model: "claude-sonnet-4-5", input: "hi", instructions: nil, maxTokens: nil, onText: nil) }
            #expect(try await f.client.status().connected == false)
            #expect(f.tokenBodies.current.count == 2)
        }

        @Test func apiFailuresMapToCodesWithoutText() async throws {
            let stub = Stub { r in
                r.url.absoluteString == ClaudeOAuth.tokenURL ? .json(["access_token": "a", "expires_in": 3600])
                    : .json(["error": ["message": "secret-detail"]], status: 429)
            }
            let client = ClaudeClient(appName: "Étude", store: InMemorySecretStore(), http: http(stub), nowMs: Clock().nowMs)
            _ = client.beginPasteSignIn()
            _ = try await client.completePasteSignIn("bare")
            do { _ = try await client.generate(model: "m", input: "x", instructions: nil, maxTokens: nil, onText: nil) } catch let e as ClaudeError {
                #expect(e.code == "quota" && !e.message.contains("secret"))
            }
            #expect(ClaudeError.http(529).code == "quota" && ClaudeError.http(404).code == "unsupported" && ClaudeError.http(500).code == "unavailable")
        }

        @Test func disconnectRemovesTokens() async throws {
            let f = ClaudeFixture()
            _ = try await f.client.signIn(openBrowser: f.open)
            try await f.client.disconnect()
            #expect(try await f.client.status().connected == false)
            #expect(try await f.store.get(ClaudeClient.recordKey)?.contains("access-1") == false)
        }
    }
}
