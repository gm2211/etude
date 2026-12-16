import Foundation
import XCTest
@testable import ByosCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Replies in order to a sign-in's requests, and records them. Synthetic tokens only.
private final class CodexStub: @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [(Int, String)]
    private(set) var requests: [URLRequest] = []

    init(_ replies: [(Int, String)]) { self.replies = replies }

    var send: HTTPSend {
        { request in
            self.lock.lock()
            defer { self.lock.unlock() }
            self.requests.append(request)
            let (status, body) = self.replies.isEmpty ? (500, "{}") : self.replies.removeFirst()
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }
}

final class CodexOAuthTests: XCTestCase {
    private func jwt(_ claims: [String: Any]) -> String {
        let payload = try! JSONSerialization.data(withJSONObject: claims)
        let body = payload.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "e30.\(body).sig"
    }

    private let noSleep: @Sendable (TimeInterval) async throws -> Void = { _ in }

    func testStartUsesTheCodexClientAndReadsTheCode() throws {
        let request = CodexOAuth.userCodeRequest()
        XCTAssertEqual(request.url?.absoluteString, "https://auth.openai.com/api/accounts/deviceauth/usercode")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: String], ["client_id": "app_EMoamEEZ73f0CkXaXp7hrann"])

        let now = Date()
        let start = try XCTUnwrap(CodexOAuth.parseDeviceStart(Data(#"{"device_auth_id":"d1","user_code":"ABCD-1234","interval":"5","expires_in":600}"#.utf8), now: now))
        XCTAssertEqual(start.userCode, "ABCD-1234")
        XCTAssertEqual(start.interval, 5)
        XCTAssertEqual(start.expiresAt, now.addingTimeInterval(600))
        XCTAssertEqual(start.pageToOpen.absoluteString, "https://auth.openai.com/codex/device")
        XCTAssertEqual(CodexOAuth.parseDeviceStart(Data(#"{"device_auth_id":"d1","usercode":"X"}"#.utf8))?.userCode, "X")
        XCTAssertNil(CodexOAuth.parseDeviceStart(Data(#"{"user_code":"X"}"#.utf8)))
    }

    func testPollWaitsForApprovalThenExchangesAndStores() async throws {
        let id = jwt(["email": "a@b.c", "https://api.openai.com/auth": ["chatgpt_account_id": "acct-1"]])
        let stub = CodexStub([
            (403, #"{"error":"pending"}"#),
            (200, #"{"authorization_code":"code-1","code_verifier":"ver-1"}"#),
            (200, #"{"access_token":"at","refresh_token":"rt","id_token":"\#(id)","expires_in":3600}"#),
        ])
        let store = MemoryTokenStore()
        let codex = CodexSignIn(store: store, send: stub.send, sleep: noSleep)
        let start = CodexOAuth.DeviceStart(deviceAuthID: "d1", userCode: "U1", interval: 5, expiresAt: Date().addingTimeInterval(60))
        let tokens = try await codex.complete(start)
        XCTAssertEqual(tokens.accessToken, "at")
        XCTAssertEqual(tokens.refreshToken, "rt")
        XCTAssertEqual(tokens.accountEmail, "a@b.c")
        XCTAssertEqual(CodexOAuth.accountID(tokens), "acct-1")
        XCTAssertEqual(store.load(), tokens)

        let exchange = stub.requests[2]
        XCTAssertEqual(exchange.url?.absoluteString, "https://auth.openai.com/oauth/token")
        let form = String(decoding: exchange.httpBody!, as: UTF8.self)
        XCTAssertTrue(form.contains("grant_type=authorization_code"))
        XCTAssertTrue(form.contains("code=code-1"))
        XCTAssertTrue(form.contains("code_verifier=ver-1"))
        XCTAssertTrue(form.contains("client_id=app_EMoamEEZ73f0CkXaXp7hrann"))
        XCTAssertTrue(form.contains("redirect_uri=https%3A%2F%2Fauth.openai.com%2Fdeviceauth%2Fcallback"))
    }

    func testExpiredCodeStopsPolling() async {
        let codex = CodexSignIn(store: MemoryTokenStore(), send: CodexStub([]).send, sleep: noSleep)
        let start = CodexOAuth.DeviceStart(deviceAuthID: "d1", userCode: "U1", interval: 3, expiresAt: Date().addingTimeInterval(-1))
        do {
            _ = try await codex.complete(start)
            XCTFail("expected expiry")
        } catch {
            XCTAssertEqual(error as? CodexOAuthError, .expired)
        }
    }

    func testRefreshKeepsOldTokensWhenLeftOutAndSignsOutOnRefusal() async throws {
        let old = OAuthTokens(accessToken: "a0", refreshToken: "r0", idToken: "i0", expiresAt: Date(), accountEmail: "a@b.c")
        let stub = CodexStub([(200, #"{"access_token":"a1","expires_in":60}"#)])
        let refreshed = try await CodexSignIn(store: MemoryTokenStore(old), send: stub.send).refresh()
        XCTAssertEqual(refreshed.accessToken, "a1")
        XCTAssertEqual(refreshed.refreshToken, "r0")
        XCTAssertEqual(refreshed.idToken, "i0")
        XCTAssertEqual(refreshed.accountEmail, "a@b.c")
        XCTAssertTrue(String(decoding: stub.requests[0].httpBody!, as: UTF8.self).contains("grant_type=refresh_token"))

        let refused = MemoryTokenStore(old)
        do {
            _ = try await CodexSignIn(store: refused, send: CodexStub([(401, "{}")]).send).refresh()
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? CodexOAuthError, .signInExpired)
        }
        XCTAssertNil(refused.load())
    }

    func testBackendRequestCarriesAccountAndCodexHeaders() throws {
        let access = jwt(["https://api.openai.com/auth": ["chatgpt_account_id": "acct-9"]])
        let tokens = OAuthTokens(accessToken: access, refreshToken: "r", expiresAt: Date().addingTimeInterval(3600))
        let input: [[String: Any]] = [["type": "message", "role": "user", "content": [["type": "input_text", "text": "hi"]]]]
        let request = try CodexOAuth.responsesRequest(model: "gpt-x", instructions: "be brief", input: input, tokens: tokens, appName: "Demo")
        XCTAssertEqual(request.url?.absoluteString, "https://chatgpt.com/backend-api/codex/responses")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(access)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "ChatGPT-Account-Id"), "acct-9")
        XCTAssertEqual(request.value(forHTTPHeaderField: "originator"), "codex_cli_rs")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "codex_cli_rs/\(CodexOAuth.clientVersion) (Demo)")
        let body = try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any]
        XCTAssertEqual(body?["model"] as? String, "gpt-x")
        XCTAssertEqual(body?["store"] as? Bool, false)
        XCTAssertEqual(body?["stream"] as? Bool, true)
        XCTAssertEqual(CodexOAuth.modelsURL.absoluteString, "https://chatgpt.com/backend-api/codex/models?client_version=\(CodexOAuth.clientVersion)")
    }

    func testModelListKeepsListedAPIModels() {
        let data = Data(#"{"models":[{"slug":"gpt-a","display_name":"GPT A","visibility":"list","supported_in_api":true},{"slug":"gpt-b","visibility":"hide"},{"slug":"gpt-c","supported_in_api":false},{"slug":"gpt-d"},{"slug":"GPT-A"}]}"#.utf8)
        XCTAssertEqual(CodexOAuth.parseModels(data), [.init(id: "gpt-a", displayName: "GPT A"), .init(id: "gpt-d", displayName: "gpt-d")])
        XCTAssertTrue(CodexOAuth.errorMessage(status: 429, data: Data(#"{"error":{"type":"usage_limit_reached"}}"#.utf8)).contains("Codex limit"))
    }

    func testSignInChoiceDefaultsToOfficialAndRemembersThePick() {
        let all = ChatGPTSignInChoices.all
        XCTAssertEqual(all.map(\.key), ["code", "official"])
        XCTAssertEqual(ChatGPTSignInChoices.defaultKey, "official")
        XCTAssertEqual(SignInChoiceOption.resolve(all, saved: nil), "code")
        XCTAssertEqual(SignInChoiceOption.resolve(all, saved: nil, defaultKey: "official"), "official")
        XCTAssertEqual(SignInChoiceOption.resolve(all, saved: "gone", defaultKey: "official"), "official")
        let defaults = UserDefaults(suiteName: "byos-sign-in-choice-tests")!
        defaults.removePersistentDomain(forName: "byos-sign-in-choice-tests")
        let store = SignInChoiceStore(prefix: "demo-sign-in:", defaults: defaults)
        XCTAssertEqual(store.read("chatgpt", options: all, defaultKey: ChatGPTSignInChoices.defaultKey), "official")
        store.write("chatgpt", options: all, key: "code")
        XCTAssertEqual(defaults.string(forKey: "demo-sign-in:chatgpt"), "code")
        XCTAssertEqual(store.read("chatgpt", options: all, defaultKey: ChatGPTSignInChoices.defaultKey), "code")
        store.write("chatgpt", options: all, key: "nope")
        XCTAssertEqual(defaults.string(forKey: "demo-sign-in:chatgpt"), "code")
    }
}
