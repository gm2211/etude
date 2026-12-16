import Foundation
import Testing
@testable import BYOSKit

private func jwt(_ claims: [String: Any]) -> String { "h.\(JS.data(claims).base64URL).s" }

private func start(_ extra: [String: Any] = [:]) -> StubResponse {
    var body: [String: Any] = ["device_code": "dev", "user_code": "ABCD-1234", "verification_uri": "https://x.ai/device",
                               "verification_uri_complete": "https://x.ai/device?c=ABCD-1234", "interval": 1, "expires_in": 300]
    for (k, v) in extra { body[k] = v }
    return .json(body)
}

private struct GrokFixture {
    let stub: Stub
    let clock = Clock()
    let store = InMemorySecretStore()
    let sleeps = Locked<[Double]>([])
    let client: GrokClient

    init(sleep: (@Sendable (Double) async throws -> Void)? = nil, _ script: @escaping @Sendable (Recorded, Int) async throws -> StubResponse) {
        let counter = Locked(0)
        let stub = Stub { r in
            #expect(Set(r.headers.keys.filter { !["Content-Length", "User-Agent", "Accept-Language", "Accept-Encoding"].contains($0) }) == ["Accept", "Content-Type"])
            #expect(r.header("Content-Type") == "application/x-www-form-urlencoded")
            #expect(r.header("Accept") == "application/json")
            let n = counter.withLock { $0 += 1; return $0 }
            return try await script(r, n)
        }
        self.stub = stub
        let clock = self.clock, sleeps = self.sleeps
        client = GrokClient(store: store, http: HTTP(session: stub.session), nowMs: clock.nowMs,
                            sleep: sleep ?? { s in sleeps.withLock { $0.append(s) }; clock.advance(s * 1000) })
    }

    func seed(_ tokens: [String: Any]) async throws { try await store.set(GrokClient.recordKey, String(decoding: JS.data(["version": 1, "tokens": tokens]), as: UTF8.self)) }
    func saved() async throws -> [String: Any] { JS.record(JS.parse(Data((try await store.get(GrokClient.recordKey) ?? "{}").utf8))) ?? [:] }
}

extension BYOS {
    @Suite struct GrokSubscription {
        @Test func deviceFlowPollsThroughPendingAndSlowDownThenLabelsFromIdToken() async throws {
            let idToken = jwt(["email": "me@example.test"])
            let f = GrokFixture { r, n in
                if r.url.absoluteString == XAIOAuth.deviceCodeURL { return start() }
                if n == 2 { return .json(["error": "authorization_pending"], status: 400) }
                if n == 3 { return .json(["error": "slow_down"], status: 400) }
                return .json(["access_token": "first-access", "refresh_token": "r1", "id_token": idToken, "expires_in": 3600])
            }
            let shown = Locked<(String, String)?>(nil)
            let status = try await f.client.signIn { url, code in shown.withLock { $0 = (url, code) } }
            #expect(shown.current?.0 == "https://x.ai/device?c=ABCD-1234" && shown.current?.1 == "ABCD-1234")
            #expect(status.connected && status.label == "me@example.test")
            let calls = f.stub.recorded
            #expect(calls[0].url.absoluteString == XAIOAuth.deviceCodeURL)
            #expect(calls[0].formPairs.map { "\($0.0)=\($0.1)" } == ["client_id=\(XAIOAuth.clientID)", "scope=\(XAIOAuth.scope)"])
            #expect(calls.filter { $0.form["grant_type"] == XAIOAuth.deviceCodeGrant }.count == 3)
            #expect(calls[1].formPairs.map(\.0) == ["grant_type", "client_id", "device_code"])
            #expect(f.sleeps.current == [1, 1, 6])
            #expect(JS.record(try await f.saved()["tokens"])?["refresh"] as? String == "r1")
            try await f.client.disconnect()
            #expect(try await f.client.status().connected == false)
        }

        @Test func labelFallsBackToGrokSubscription() async throws {
            let f = GrokFixture { r, _ in r.url.absoluteString == XAIOAuth.deviceCodeURL ? start() : .json(["access_token": "a", "refresh_token": "r"]) }
            #expect(try await f.client.signIn { _, _ in }.label == "Grok subscription")
        }

        @Test func declinedExpiredMalformedAndUnreachableFailWithFixedCodes() async throws {
            func code(_ script: @escaping @Sendable (Recorded, Int) async throws -> StubResponse) async -> String {
                let f = GrokFixture(script)
                do { _ = try await f.client.signIn { _, _ in }; return "none" } catch { return (error as? GrokError)?.code ?? "\(error)" }
            }
            let dev = XAIOAuth.deviceCodeURL
            #expect(await code { r, _ in r.url.absoluteString == dev ? start() : .json(["error": "access_denied"], status: 400) } == "declined")
            #expect(await code { r, _ in r.url.absoluteString == dev ? start() : .json(["error": "authorization_denied"], status: 400) } == "declined")
            #expect(await code { r, _ in r.url.absoluteString == dev ? start() : .json(["error": "expired_token"], status: 400) } == "expired")
            #expect(await code { r, _ in r.url.absoluteString == dev ? start() : .json(["error": "weird"], status: 400) } == "auth-failed")
            #expect(await code { r, _ in r.url.absoluteString == dev ? start() : .json(["nothing": 1]) } == "auth-failed")
            #expect(await code { r, _ in r.url.absoluteString == dev ? start(["verification_uri": "http://x.ai/d", "verification_uri_complete": NSNull()]) : .json([:]) } == "unavailable")
            #expect(await code { _, _ in throw URLError(.notConnectedToInternet) } == "unavailable")
            // A code never approved times out as expired once the deadline passes.
            #expect(await code { r, _ in r.url.absoluteString == dev ? start(["expires_in": 3]) : .json(["error": "authorization_pending"], status: 400) } == "expired")
        }

        @Test func signInIsSingleFlightAndCancelable() async throws {
            let f = GrokFixture(sleep: { _ in try await Task.sleep(nanoseconds: 60_000_000_000) }) { r, _ in
                r.url.absoluteString == XAIOAuth.deviceCodeURL ? start() : .json(["error": "authorization_pending"], status: 400)
            }
            let shown = Locked(false)
            let first = Task { try await f.client.signIn { _, _ in shown.withLock { $0 = true } } }
            try await waitUntil { shown.current }
            await expectError("busy") { try await f.client.signIn { _, _ in } }
            first.cancel()
            do { _ = try await first.value; Issue.record("expected canceled") } catch { #expect((error as? GrokError)?.code == "canceled") }
        }

        @Test func freshTokensNeedNoNetworkAndNearExpiryRefreshKeepsOldGrant() async throws {
            let f = GrokFixture { _, _ in .json(["access_token": "new-access", "expires_in": 3600]) }
            try await f.seed(["access": "old", "refresh": "r", "expiresAt": f.clock.nowMs() + 3_600_000])
            #expect(try await f.client.accessToken() == "old")
            #expect(f.stub.recorded.isEmpty)
            f.clock.advance(3_600_000 - 200_000)   // inside the 5 minute window
            #expect(try await f.client.accessToken() == "new-access")
            #expect(f.stub.recorded[0].formPairs.map { "\($0.0)=\($0.1)" } == ["grant_type=refresh_token", "refresh_token=r", "client_id=\(XAIOAuth.clientID)"])
            #expect(f.stub.recorded[0].url.absoluteString == XAIOAuth.tokenURL)
            #expect(JS.record(try await f.saved()["tokens"])?["refresh"] as? String == "r")
        }

        @Test func rotatedGrantIsPersistedEvenWhenTheCallerCancels() async throws {
            let gate = Locked(false)
            let f = GrokFixture { _, _ in
                while !gate.current { try await Task.sleep(nanoseconds: 2_000_000) }
                return .json(["access_token": "a2", "refresh_token": "r2", "expires_in": 3600])
            }
            try await f.seed(["access": "old", "refresh": "r1", "expiresAt": f.clock.nowMs() + 1000])
            let t = Task { try await f.client.accessToken() }
            try await waitUntil { !f.stub.recorded.isEmpty }
            t.cancel()
            gate.withLock { $0 = true }
            do { _ = try await t.value; Issue.record("expected canceled") } catch { #expect((error as? GrokError)?.code == "canceled") }
            #expect(f.stub.recorded.count == 1)
            #expect(JS.record(try await f.saved()["tokens"])?["refresh"] as? String == "r2")
        }

        @Test func refresh400Or401DeletesTokensOtherFailuresKeepAValidToken() async throws {
            for status in [400, 401] {
                let f = GrokFixture { _, _ in .json(["error": "invalid_grant"], status: status) }
                try await f.seed(["access": "old", "refresh": "r", "expiresAt": f.clock.nowMs() + 1000])
                await expectError("reconnect-required") { try await f.client.accessToken() }
                #expect(try await f.client.status().connected == false)
            }
            let f = GrokFixture { _, _ in .json([:], status: 503) }
            try await f.seed(["access": "old", "refresh": "r", "expiresAt": f.clock.nowMs() + 1000])
            #expect(try await f.client.accessToken() == "old")
            #expect(try await f.client.status().connected)
            f.clock.advance(2000)
            await expectError("unavailable") { try await f.client.accessToken() }
            #expect(try await f.client.status().connected)
            let offline = GrokFixture { _, _ in throw URLError(.notConnectedToInternet) }
            try await offline.seed(["access": "old", "refresh": "r", "expiresAt": offline.clock.nowMs() - 1])
            await expectError("unavailable") { try await offline.client.accessToken() }
        }

        @Test func noTokensOrExpiredWithoutRefreshMeansReconnect() async throws {
            let f = GrokFixture { _, _ in throw URLError(.badURL) }
            await expectError("reconnect-required") { try await f.client.accessToken() }
            try await f.seed(["access": "a", "expiresAt": f.clock.nowMs() + 1000])
            #expect(try await f.client.accessToken() == "a")
            try await f.seed(["access": "a", "expiresAt": f.clock.nowMs() - 1])
            await expectError("reconnect-required") { try await f.client.accessToken() }
            #expect(f.stub.recorded.isEmpty)
        }

        @Test func rejectedTokenRefreshesUnlessAlreadyRotated() async throws {
            let f = GrokFixture { _, _ in .json(["access_token": "rotated", "refresh_token": "r2", "expires_in": 3600]) }
            try await f.seed(["access": "stale", "refresh": "r1", "expiresAt": f.clock.nowMs() + 3_600_000])
            #expect(try await f.client.accessToken(rejected: "stale") == "rotated")
            #expect(try await f.client.accessToken(rejected: "stale") == "rotated")
            #expect(f.stub.recorded.count == 1)
        }

        @Test func concurrentCallersSpendOneGrant() async throws {
            let f = GrokFixture { _, _ in
                try await Task.sleep(nanoseconds: 20_000_000)
                return .json(["access_token": "a2", "refresh_token": "r2", "expires_in": 3600])
            }
            try await f.seed(["access": "old", "refresh": "r1", "expiresAt": f.clock.nowMs() + 1000])
            async let a = f.client.accessToken()
            async let b = f.client.accessToken()
            async let c = f.client.accessToken()
            #expect(try await [a, b, c] == ["a2", "a2", "a2"])
            #expect(f.stub.recorded.count == 1)
        }

        @Test func runRetriesOnceOn401Only() async throws {
            let f = GrokFixture { _, _ in .json(["access_token": "a2", "refresh_token": "r2", "expires_in": 3600]) }
            try await f.seed(["access": "a1", "refresh": "r1", "expiresAt": f.clock.nowMs() + 3_600_000])
            var seen: [String] = []
            let out = try await f.client.run { access -> String in
                seen.append(access)
                if access == "a1" { throw ProviderRequestError(message: "nope", status: 401) }
                return "ok"
            }
            #expect(out == "ok" && seen == ["a1", "a2"] && f.stub.recorded.count == 1)
            do { _ = try await f.client.run { _ -> String in throw ProviderRequestError(message: "x", status: 403) } } catch {
                #expect((error as? ProviderRequestError)?.status == 403)
            }
            #expect(f.stub.recorded.count == 1)
            var attempts = 0
            do { _ = try await f.client.run { _ -> String in attempts += 1; throw ProviderRequestError(message: "x", status: 401) } } catch {
                #expect((error as? ProviderRequestError)?.status == 401)
            }
            #expect(attempts == 2)
        }

        @Test func importTokensValidates() async throws {
            let f = GrokFixture { _, _ in throw URLError(.badURL) }
            let s = try await f.client.importTokens(access: "a", refresh: "r", expiresAt: f.clock.nowMs() + 3_600_000, label: "imported")
            #expect(s.connected && s.label == "imported")
            #expect(try await f.client.accessToken() == "a")
            await expectError("invalid-response") { try await f.client.importTokens(access: "", refresh: nil, expiresAt: 1) }
            await expectError("invalid-response") { try await f.client.importTokens(access: "a", refresh: nil, expiresAt: .nan) }
        }

        @Test func corruptStorageIsStorageUnavailable() async throws {
            let f = GrokFixture { _, _ in throw URLError(.badURL) }
            try await f.store.set(GrokClient.recordKey, "not json")
            await expectError("storage-unavailable") { try await f.client.status() }
        }
    }
}
