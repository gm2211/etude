import Foundation
import Testing
@testable import BYOSKit

/// An async byte source delivering `chunks` one by one.
struct Chunks: AsyncSequence {
    typealias Element = UInt8
    let chunks: [[UInt8]]
    struct AsyncIterator: AsyncIteratorProtocol {
        var flat: [UInt8]
        var i = 0
        mutating func next() async -> UInt8? {
            guard i < flat.count else { return nil }
            defer { i += 1 }
            return flat[i]
        }
    }
    func makeAsyncIterator() -> AsyncIterator { AsyncIterator(flat: chunks.flatMap { $0 }) }
}

extension BYOS {
    @Suite struct SSEParsing {
        @Test func linesSurviveEverySplitPointIncludingMidUTF8() throws {
            let text = "data: {\"t\":\"héllo 🙂\"}\r\n: keepalive\n\ndata: second\r\n\r\ndata: [DONE]\npartial"
            let bytes = Array(text.utf8)
            let expected = ["data: {\"t\":\"héllo 🙂\"}", ": keepalive", "", "data: second", "", "data: [DONE]", "partial"]
            for cut in 0...bytes.count {
                for strict in [false, true] {
                    var s = SSELineSplitter(strict: strict)
                    var lines = try s.push(bytes[0..<cut])
                    lines += try s.push(bytes[cut...])
                    if let last = try s.finish() { lines.append(last) }
                    #expect(lines == expected, "cut \(cut)")
                }
            }
        }

        @Test func everyByteAsItsOwnChunk() async throws {
            let text = "data: {\"a\":\"日本\"}\r\n\r\ndata: x\n\n"
            var seen: [String] = []
            try await SSE.forEachLine(Chunks(chunks: Array(text.utf8).map { [$0] })) { seen.append($0); return false }
            #expect(seen == ["data: {\"a\":\"日本\"}", "", "data: x", ""])
        }

        @Test func strictModeRejectsInvalidUTF8() {
            var s = SSELineSplitter(strict: true)
            #expect(throws: SSELineSplitter.InvalidUTF8.self) { _ = try s.push([0x64, 0xFF, 0x0A]) }
            var lax = SSELineSplitter()
            #expect((try? lax.push([0x64, 0xFF, 0x0A])) == ["d\u{FFFD}"])
        }

        @Test func lineClassification() {
            #expect(SSE.parseLine("data: [DONE]") == nil)
            #expect(SSE.parseLine("   ") == nil)
            #expect(SSE.parseLine("event: x") == nil)
            #expect(SSE.parseLine("data:") == nil)
            #expect(SSE.parseLine(": keepalive") == .comment("keepalive"))
            #expect(SSE.parseLine("data:{\"a\":1}") == .data("{\"a\":1}"))
            #expect(SSE.parseLine("  data:  x  \r") == .data("x"))
        }

        @Test func eventsJoinMultiLineDataAndSplitAtBlankLines() async throws {
            var asm = SSEEventAssembler()
            var events: [String] = []
            try await SSE.forEachLine(Chunks(chunks: [Array("event: a\ndata: one\r\ndata: two\r\n\r\n\n\ndata: three".utf8)])) { line in
                if let e = asm.push(line) { events.append(e) }
                return false
            }
            if let rest = asm.finish() { events.append(rest) }
            #expect(events == ["event: a\ndata: one\ndata: two", "data: three"])
        }

        @Test func stopsEarlyWhenAsked() async throws {
            var n = 0
            let stopped = try await SSE.forEachLine(Chunks(chunks: [Array("a\nb\nc\n".utf8)])) { _ in n += 1; return n == 2 }
            #expect(stopped && n == 2)
        }
    }

    @Suite struct Encodings {
        @Test func pkceS256MatchesRFC7636() {
            #expect(Crypto.s256("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        }

        @Test func pkceLengths() {
            let claude = ClaudeOAuth.PKCE.make(redirectUri: "x")
            #expect(claude.verifier.count == 43)      // 32 random bytes
            #expect(claude.state.count == 43)
            #expect(claude.challenge == Crypto.s256(claude.verifier))
            #expect(claude.verifier.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil)
            #expect(Crypto.randomBase64URL(48).count == 64)   // the ChatGPT verifier
            #expect(ClaudeOAuth.PKCE.make(redirectUri: "x").verifier != claude.verifier)
        }

        @Test func formEncodingMatchesURLSearchParams() {
            #expect(Form.encode([("a", "x y:z/é*-._~!")]) == "a=x+y%3Az%2F%C3%A9*-._%7E%21")
            #expect(Form.decode("a=x+y%3Az&b=") .map { "\($0.0)=\($0.1)" } == ["a=x y:z", "b="])
        }

        @Test func base64URLRoundTrip() {
            let d = Data((0..<255).map { UInt8($0) })
            #expect(Data(base64URL: d.base64URL) == d)
            #expect(!d.base64URL.contains("=") && !d.base64URL.contains("+") && !d.base64URL.contains("/"))
        }

        @Test func redactionCollapseAndCap() {
            let e = ProviderRequestError(message: "bad key   sk-123\n here " + String(repeating: "x", count: 400), status: 429)
            let p = PublicErrors.from(e, secrets: ["sk-123"])
            #expect(p.code == "quota")
            #expect(!p.message.contains("sk-123") && p.message.hasPrefix("bad key [redacted] here "))
            #expect(p.message.utf16.count == 200)
            #expect(PublicErrors.from(TransportError.network).message == "The provider is unavailable. Try again later.")
            #expect(PublicErrors.from(ProviderRequestError(message: "", status: 401), who: "Groq") == BYOSError(code: "reconnect-required", message: "Groq rejected the credential."))
            #expect(PublicErrors.from(ProviderRequestError(message: "", status: 402), who: "Groq").message == "Groq usage is limited.")
            #expect(PublicErrors.from(CancellationError()) == .canceled)
            #expect(PublicErrors.from(ProviderRequestError(message: "OpenRouter rejected this key.", status: 500, openRouterAuth: true)).code == "reconnect-required")
        }

        @Test func classification() {
            #expect(ProviderErrors.classify(ProviderRequestError(message: "s", status: 401)) == .auth)
            #expect(ProviderErrors.classify(ProviderRequestError(message: "s", status: 403)) == .auth)
            #expect(ProviderErrors.classify(ProviderRequestError(message: "s", status: 402)) == .quota)
            #expect(ProviderErrors.classify(ProviderRequestError(message: "s", status: 429)) == .quota)
            #expect(ProviderErrors.classify(ProviderRequestError(message: "s", status: 500)) == .unavailable)
            #expect(ProviderErrors.classify(CancellationError()) == .aborted)
            #expect(ProviderErrors.classify(TransportError.network) == .unavailable)
        }

        @Test func publicizeHidesUnknownErrors() {
            struct Secretive: Error { let detail = "secret-token-123" }
            let e = PublicErrors.publicize(Secretive())
            #expect(e == BYOSError(code: "unavailable", message: "The operation could not be completed."))
            #expect(PublicErrors.publicize(GrokError("busy")).message == "The operation could not be completed.")
            #expect(PublicErrors.publicize(ClaudeError("port-in-use")).message.contains("paste-code"))
            #expect(PublicErrors.publicize(ChatGPTError("canceled")) == .canceled)
        }
    }

    @Suite struct XAIConformance {
        static func vectors() throws -> [String: Any] {
            let url = try #require(Bundle.module.url(forResource: "xai-oauth", withExtension: "json"))
            return try #require(JS.record(JS.parse(try Data(contentsOf: url))))
        }

        @Test func constantsAndHeaders() throws {
            let v = try Self.vectors()
            let c = try #require(JS.record(v["constants"]))
            #expect(c["clientId"] as? String == XAIOAuth.clientID)
            #expect(c["deviceCodeUrl"] as? String == XAIOAuth.deviceCodeURL)
            #expect(c["tokenUrl"] as? String == XAIOAuth.tokenURL)
            #expect(c["scope"] as? String == XAIOAuth.scope)
            #expect(c["deviceCodeGrant"] as? String == XAIOAuth.deviceCodeGrant)
            #expect(JS.number(c["refreshWindowMs"]) == XAIOAuth.refreshWindowMs)
            #expect(JS.number(c["defaultLifetimeSeconds"]) == XAIOAuth.defaultLifetimeSeconds)
            #expect(JS.number(c["deviceMaxWaitSeconds"]) == XAIOAuth.deviceMaxWaitSeconds)
            #expect(JS.number(c["deviceDefaultExpiresSeconds"]) == XAIOAuth.deviceDefaultExpiresSeconds)
            #expect(JS.number(c["slowDownSeconds"]) == XAIOAuth.slowDownSeconds)
            #expect(v["headers"] as? [String: String] == XAIOAuth.formHeaders)
        }

        @Test func requests() throws {
            let v = try Self.vectors()
            for case let r as [String: Any] in try #require(v["requests"] as? [Any]) {
                let input = try #require(JS.record(r["input"]))
                let req: XAIOAuth.Request = switch input["kind"] as? String {
                case "device_start": .deviceStart
                case "device_code": .deviceCode(input["deviceCode"] as! String)
                default: .refresh(input["refreshToken"] as! String)
                }
                let fields = (r["fields"] as! [[String]]).map { ($0[0], $0[1]) }
                #expect(XAIOAuth.fields(req).map { "\($0.0)=\($0.1)" } == fields.map { "\($0.0)=\($0.1)" }, "\(r["name"]!)")
                #expect(XAIOAuth.body(req) == r["body"] as? String, "\(r["name"]!)")
                #expect(XAIOAuth.url(req) == r["url"] as? String)
            }
        }

        @Test func tokenResponses() throws {
            let v = try Self.vectors()
            let now = try #require(JS.number(v["now"]))
            for case let t as [String: Any] in try #require(v["tokenResponses"] as? [Any]) {
                let got = XAIOAuth.parseTokens(t["payload"], previousRefreshToken: t["previousRefreshToken"] as? String, nowMs: now)
                if let e = JS.record(t["expected"]) {
                    let want = XAIOAuth.Tokens(accessToken: e["accessToken"] as! String, refreshToken: e["refreshToken"] as? String,
                                               idToken: e["idToken"] as? String, expiresAt: JS.number(e["expiresAt"])!)
                    #expect(got == want, "\(t["name"]!)")
                } else {
                    #expect(got == nil, "\(t["name"]!)")
                }
            }
        }

        @Test func deviceStart() throws {
            let v = try Self.vectors()
            let now = try #require(JS.number(v["now"]))
            for case let t as [String: Any] in try #require(v["deviceStart"] as? [Any]) {
                let got = XAIOAuth.parseDeviceStart(t["payload"], nowMs: now)
                if let e = JS.record(t["expected"]) {
                    let want = XAIOAuth.DeviceStart(deviceCode: e["deviceCode"] as! String, userCode: e["userCode"] as! String,
                                                    verificationUri: e["verificationUri"] as! String,
                                                    verificationUriComplete: e["verificationUriComplete"] as? String,
                                                    intervalSeconds: JS.number(e["intervalSeconds"])!, expiresAt: JS.number(e["expiresAt"])!)
                    #expect(got == want, "\(t["name"]!)")
                } else {
                    #expect(got == nil, "\(t["name"]!)")
                }
            }
        }

        @Test func pollAndRefreshClassification() throws {
            let v = try Self.vectors()
            for case let p as [String: Any] in try #require(v["pollErrors"] as? [Any]) {
                #expect(XAIOAuth.classifyPoll(status: Int(JS.number(p["status"])!), body: p["body"]).rawValue == p["expected"] as? String)
            }
            for case let r as [String: Any] in try #require(v["refreshFailures"] as? [Any]) {
                #expect((XAIOAuth.refreshFailureIsFatal(Int(JS.number(r["status"])!)) ? "reconnect" : "transient") == r["expected"] as? String)
            }
        }
    }
}
