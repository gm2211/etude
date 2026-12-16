import Foundation
import Testing
@testable import BYOSKit

private func collect(_ p: any KeyProvider, _ key: String, model: String = "m", messages: [ChatMessage]) async throws -> [ChatEvent] {
    let events = Locked<[ChatEvent]>([])
    try await p.stream(key, model: model, messages: messages) { e in events.withLock { $0.append(e) } }
    return events.current
}

private func lines(_ ls: [String]) -> String { ls.map { "\($0)\n" }.joined() }

private let grokIDs = ["grok-4.20-0309-non-reasoning", "grok-4.20-0309-reasoning", "grok-4.20-multi-agent-0309", "grok-4.3", "grok-4.5", "grok-4.6", "grok-4.7"]
private let grokNewestFirst = ["grok-4.7", "grok-4.6", "grok-4.5", "grok-4.3", "grok-4.20-0309-non-reasoning", "grok-4.20-0309-reasoning", "grok-4.20-multi-agent-0309"]

private func errorOf(_ body: () async throws -> Any) async -> ProviderRequestError? {
    do { _ = try await body(); return nil } catch { return error as? ProviderRequestError }
}

extension BYOS {
    @Suite struct KeyProviders {
        @Test func endpointsAreTheProviderHosts() {
            #expect(CloudEndpoint.openRouterBase == "https://openrouter.ai/api/v1")
            #expect(CloudEndpoint.xaiBase == "https://api.x.ai/v1")
            #expect(CloudEndpoint.groqBase == "https://api.groq.com/openai/v1")
            #expect(CloudEndpoint.huggingFaceBase == "https://router.huggingface.co/v1")
        }

        @Test func chatStreamsTextReasoningAndUsageAndSendsTheTokenOnlyToTheProvider() async throws {
            let stub = Stub { _ in .text(lines([": keepalive", #"data: {"choices":[{"delta":{"reasoning":"thinking"}}]}"#,
                                                #"data: {"choices":[{"delta":{"content":"Hel"}}]}"#, #"data: {"choices":[{"delta":{"content":"lo"}}]}"#,
                                                #"data: {"choices":[],"usage":{"prompt_tokens":3,"completion_tokens":2}}"#, "data: [DONE]"]), chunkSize: 9) }
            let p = CompatibleProvider(http: http(stub), baseURL: CloudEndpoint.groqBase)
            let events = try await collect(p, "secret", messages: [ChatMessage(role: "user", content: "hi")])
            #expect(events == [.reasoning("thinking"), .text("Hel"), .text("lo"), .usage(input: 3, output: 2, cost: nil)])
            let calls = stub.recorded
            #expect(calls.count == 1)
            #expect(calls[0].url.absoluteString == "https://api.groq.com/openai/v1/chat/completions" && calls[0].method == "POST")
            #expect(calls[0].header("Authorization") == "Bearer secret" && calls[0].header("Content-Type") == "application/json")
            let body = calls[0].json
            #expect(body["model"] as? String == "m" && JS.bool(body["stream"]) == true)
            #expect(body["messages"] as? [[String: String]] == [["role": "user", "content": "hi"]])
            #expect(JS.bool(JS.record(body["stream_options"])?["include_usage"]) == true)
        }

        @Test func reasoningContentIsReasoningToo() async throws {
            let stub = Stub { _ in .text(sse([["choices": [["delta": ["reasoning_content": "r"]]]], ["choices": [["delta": ["content": "t"]]]]])) }
            let events = try await collect(CompatibleProvider(http: http(stub), baseURL: CloudEndpoint.huggingFaceBase), "k", messages: [])
            #expect(events == [.reasoning("r"), .text("t")])
        }

        @Test func chatSurfacesARefusalWithItsStatusAndRedactsTheCredential() async {
            let stub = Stub { _ in .json(["code": "x", "error": "Incorrect API key: bad-secret"], status: 401) }
            let e = await errorOf { try await collect(CompatibleProvider(http: http(stub), baseURL: CloudEndpoint.xaiBase), "bad-secret", messages: []) }
            #expect(e?.message == "Incorrect API key: [redacted]" && e?.status == 401)
        }

        @Test func anErrorInsideTheStreamStopsIt() async {
            let stub = Stub { _ in .text(sse([["choices": [["delta": ["content": "He"]]]], ["error": ["message": "overloaded for key-1"]]])) }
            let e = await errorOf { try await collect(CompatibleProvider(http: http(stub), baseURL: CloudEndpoint.groqBase), "key-1", messages: []) }
            #expect(e?.message == "overloaded for [redacted]" && e?.status == 200)
        }

        @Test func modelListsComeFromTheProvider() async throws {
            let stub = Stub { r in
                r.url.host == "api.x.ai" ? .json(["data": [["id": "grok-b"], ["id": "grok-a", "name": "Grok A"]]])
                    : .json(["data": [["id": "good", "name": "GPT-5.6", "supported_parameters": ["tools"]], ["id": "no-tools"]]])
            }
            #expect(try await CompatibleProvider(http: http(stub), baseURL: CloudEndpoint.xaiBase).listModels("k")
                == [BYOSModel(id: "grok-b", name: "grok-b"), BYOSModel(id: "grok-a", name: "Grok A")])
            #expect(try await OpenRouterProvider(http: http(stub), appTitle: "Étude", referer: "https://github.com/gm2211/etude").listModels("k")
                == [BYOSModel(id: "good", name: "GPT-5.6")])
            #expect(stub.recorded.map(\.url.absoluteString) == ["https://api.x.ai/v1/models", "https://openrouter.ai/api/v1/models"])
            #expect(stub.recorded.allSatisfy { $0.header("Authorization") == "Bearer k" })
        }

        @Test func modelListsDropRepeatsAndNonChatModels() async throws {
            let stub = Stub { _ in .json(["data": [["id": "grok-4.7", "created": 1790000000], ["id": "grok-4.20-0309-reasoning", "created": 1773000000],
                                                    ["id": "grok-imagine-image-2.0"], ["id": "grok-4.3", "created": 1776000000],
                                                    ["id": "grok-imagine-video-1.5-lite"], ["id": "grok-4.7"], ["id": "grok-build-0.1"]]]) }
            #expect(try await CompatibleProvider(http: http(stub), baseURL: CloudEndpoint.xaiBase).listModels("k").map(\.id)
                == ["grok-4.7", "grok-4.3", "grok-4.20-0309-reasoning", "grok-build-0.1"])
        }

        @Test func modelListsPutTheNewestFlagshipFirstAndDatedVariantsBelowIt() async throws {
            let rows: [[String: Any]] = [["id": "grok-4.20-0309-non-reasoning", "created": 1773000000], ["id": "grok-4.20-0309-reasoning", "created": 1773000000],
                                         ["id": "grok-4.20-multi-agent-0309", "created": 1773000000], ["id": "grok-4.3", "created": 1776000000],
                                         ["id": "grok-4.5", "created": 1781000000], ["id": "grok-4.6", "created": 1785000000],
                                         ["id": "grok-4.7-1015", "created": 1790000000], ["id": "grok-4.7", "created": 1790000000]]
            let body = String(decoding: JS.data(["data": rows]), as: UTF8.self)
            let stub = Stub { _ in .text(body) }
            #expect(try await CompatibleProvider(http: http(stub), baseURL: CloudEndpoint.xaiBase).listModels("k").map(\.id) == [
                "grok-4.7", "grok-4.7-1015", "grok-4.6", "grok-4.5", "grok-4.3",
                "grok-4.20-0309-non-reasoning", "grok-4.20-0309-reasoning", "grok-4.20-multi-agent-0309"])
        }

        @Test func modelListsWithoutCreatedGiveTheSameOrder() async throws {
            let stub = Stub { _ in .json(["data": grokIDs.map { ["id": $0] }]) }
            #expect(try await CompatibleProvider(http: http(stub), baseURL: CloudEndpoint.xaiBase).listModels("k").map(\.id) == grokNewestFirst)
        }

        @Test func modelListsWithCreatedTimestampsGiveTheSameOrder() async throws {
            let created = ["grok-4.3": 1776000000, "grok-4.5": 1781000000, "grok-4.6": 1785000000, "grok-4.7": 1790000000]
            let stub = Stub { _ in .json(["data": grokIDs.map { ["id": $0, "created": created[$0] ?? 1773000000] }]) }
            #expect(try await CompatibleProvider(http: http(stub), baseURL: CloudEndpoint.xaiBase).listModels("k").map(\.id) == grokNewestFirst)
        }

        @Test func nonChatModelsAreRecognizedByIdWordsNotSubstrings() {
            for id in ["grok-4.7", "grok-build-0.1", "llama-3.2-11b-vision-instruct", "gpt-5", "qwen3-32b"] { #expect(Catalog.isChatModel(id), "\(id)") }
            for id in ["grok-imagine-image", "grok-imagine-video-1.5", "dall-e-3", "gpt-image-1", "text-embedding-3-small", "whisper-large-v3", "playai-tts",
                       "omni-moderation-latest", "imagen-4.0-generate-001", "gemini-2.5-flash-image-preview", "nano-banana-pro", "veo-3.0-generate-preview",
                       "lyria-realtime"] { #expect(!Catalog.isChatModel(id), "\(id)") }
        }

        @Test func modelDiscoveryRedactsCredentialsEchoedInErrors() async {
            let stub = Stub { _ in .json(["error": ["message": "Rejected secret-key"]], status: 401) }
            let e = await errorOf { try await CompatibleProvider(http: http(stub), baseURL: CloudEndpoint.xaiBase).listModels("secret-key") }
            #expect(e?.message == "Rejected [redacted]" && e?.status == 401)
        }

        @Test func modelDiscoveryFailuresCarryTheStatusAndKeepTheirMessage() async {
            let credits = Stub { _ in .json(["error": ["message": "Insufficient credits for sk-secret-key"]], status: 402) }
            let e1 = await errorOf { try await CompatibleProvider(http: http(credits), baseURL: CloudEndpoint.groqBase).listModels("sk-secret-key") }
            #expect(e1?.status == 402 && e1?.message.contains("Insufficient credits") == true && e1?.message.contains("sk-secret-key") == false)
            let down = Stub { _ in .json([String: Any](), status: 503) }
            let e2 = await errorOf { try await CompatibleProvider(http: http(down), baseURL: CloudEndpoint.groqBase).listModels("k") }
            #expect(e2?.status == 503 && e2?.message == "Could not load models.")
            let or = OpenRouterProvider(http: http(down), appTitle: "Étude", referer: "r")
            let e3 = await errorOf { try await or.listModels("k") }
            #expect(e3?.status == 503 && e3?.message == "Could not load OpenRouter models.")
            let forbidden = Stub { _ in .json([String: Any](), status: 403) }
            let e4 = await errorOf { try await OpenRouterProvider(http: http(forbidden), appTitle: "Étude", referer: "r").listModels("k") }
            #expect(e4?.status == 403 && e4?.openRouterAuth == true && e4?.message == "OpenRouter rejected this key. Reconnect your OpenRouter account.")
        }

        @Test func openRouterSortsByFitThenNameAndStreamsWithTheSiteHeaders() async throws {
            let stub = Stub { r in
                if r.path.hasSuffix("/models") {
                    return .json(["data": [["id": "z/tiny-lite", "name": "Tiny Lite", "supported_parameters": ["tools"]],
                                           ["id": "x/other", "name": "Beta", "supported_parameters": ["tools"]],
                                           ["id": "x/other2", "name": "Alpha", "supported_parameters": ["tools"]],
                                           ["id": "anthropic/claude-sonnet-4.5", "name": "Claude Sonnet 4.5", "supported_parameters": ["tools", "reasoning"]]]])
                }
                return .text(sse([["choices": [["delta": ["content": "ok"]]]]]))
            }
            let p = OpenRouterProvider(http: http(stub), appTitle: "Étude", referer: "https://github.com/gm2211/etude")
            #expect(try await p.listModels("k").map(\.id) == ["anthropic/claude-sonnet-4.5", "x/other2", "x/other", "z/tiny-lite"])
            #expect(try await collect(p, "k", messages: []) == [.text("ok")])
            let chat = try #require(stub.requests("/chat/completions").first)
            #expect(chat.url.absoluteString == "https://openrouter.ai/api/v1/chat/completions")
            #expect(chat.header("HTTP-Referer") == "https://github.com/gm2211/etude" && chat.header("X-OpenRouter-Title") == "Étude")
        }

        @Test func keysAreCheckedWhereTheModelListIsPublic() async throws {
            // OpenRouter's and Hugging Face's model lists answer 200 for any key; validation asks an endpoint that needs one.
            let stub = Stub { r in
                let ok = r.header("Authorization") == "Bearer good"
                if r.url.absoluteString == "https://openrouter.ai/api/v1/key" || r.url.absoluteString == CompatibleProvider.huggingFaceWhoAmI {
                    return ok ? .json(["data": [String: Any]()]) : .json(["error": ["message": "bad"]], status: 401)
                }
                return .json(["data": [["id": "m", "supported_parameters": ["tools"]]]])
            }
            let or = OpenRouterProvider(http: http(stub), appTitle: "Étude", referer: "r")
            let hf = CompatibleProvider(http: http(stub), baseURL: CloudEndpoint.huggingFaceBase, keyCheckURL: CompatibleProvider.huggingFaceWhoAmI)
            #expect(try await or.validate("good").map(\.id) == ["m"])
            #expect(try await hf.validate("good").map(\.id) == ["m"])
            let e1 = await errorOf { try await or.validate("bad") }
            #expect(e1?.status == 401 && e1?.openRouterAuth == true)
            #expect(await errorOf { try await hf.validate("bad") }?.status == 401)
            #expect(try await or.listModels("bad").count == 1)
            let before = stub.recorded.count
            _ = try await CompatibleProvider(http: http(stub), baseURL: CloudEndpoint.groqBase).validate("bad")
            #expect(stub.recorded.count == before + 1 && stub.recorded.last?.path.hasSuffix("/models") == true)
        }

        @Test func consumerStoppingEarlyCancelsTheRequest() async throws {
            let stub = Stub { _ in var r = StubResponse.text(sse([["choices": [["delta": ["content": "first"]]]]])); r.hang = true; return r }
            let p = CompatibleProvider(http: http(stub), baseURL: CloudEndpoint.groqBase)
            let got = Locked(false)
            let t = Task { try await p.stream("k", model: "m", messages: []) { _ in got.withLock { $0 = true } } }
            try await waitUntil { got.current }
            t.cancel()
            _ = await t.result
            try await waitUntil { stub.stopped.current > 0 }
        }

        @Test func claudeAPIKeysAndSubscriptionTokens() async throws {
            #expect(!ClaudeAPIProvider.isSubscription("sk-ant-api03-x") && ClaudeAPIProvider.isSubscription("sk-ant-oat01-x"))
            let stub = Stub { _ in .json(["data": [["id": "claude-opus-5-5", "display_name": "Claude Opus 5.5"], ["id": "bad id"], ["id": "claude-x"]]]) }
            let p = ClaudeAPIProvider(http: http(stub))
            #expect(try await p.listModels("sk-ant-api03-x") == [BYOSModel(id: "claude-opus-5-5", name: "Claude Opus 5.5"), BYOSModel(id: "claude-x", name: "claude-x")])
            let first = stub.recorded[0]
            #expect(first.url.absoluteString == "https://api.anthropic.com/v1/models?limit=100")
            #expect(first.header("x-api-key") == "sk-ant-api03-x" && first.header("Authorization") == nil)
            #expect(first.header("anthropic-dangerous-direct-browser-access") == "true" && first.header("anthropic-version") == "2023-06-01")
            _ = try await p.listModels("sk-ant-oat01-x")
            let h = stub.recorded[1]
            #expect(h.header("Authorization") == "Bearer sk-ant-oat01-x" && h.header("x-api-key") == nil)
            #expect(h.header("anthropic-beta")?.contains("oauth-2025-04-20") == true)
        }

        @Test func claudeModelListFollowsPages() async throws {
            let stub = Stub { r in
                r.url.query?.contains("after_id=") == true ? .json(["data": [["id": "m2"]], "has_more": false])
                    : .json(["data": [["id": "m1"]], "has_more": true, "last_id": "m1 x"])
            }
            #expect(try await ClaudeAPIProvider(http: http(stub)).listModels("sk-ant-api03-x").map(\.id) == ["m1", "m2"])
            #expect(stub.recorded[1].url.absoluteString == "https://api.anthropic.com/v1/models?limit=100&after_id=m1%20x")
        }

        @Test func claudeStreamsTextThinkingAndUsage() async throws {
            let stub = Stub { _ in .text(lines(["event: message_start", #"data: {"type":"message_start","message":{"usage":{"input_tokens":9}}}"#,
                                                #"data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"hmm"}}"#,
                                                #"data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Hi"}}"#,
                                                #"data: {"type":"message_delta","usage":{"output_tokens":4}}"#])) }
            let events = try await collect(ClaudeAPIProvider(http: http(stub)), "sk-ant-api03-x",
                                           messages: [ChatMessage(role: "system", content: "be brief"), ChatMessage(role: "user", content: "hi")])
            #expect(events == [.reasoning("hmm"), .text("Hi"), .usage(input: 9, output: 4, cost: nil)])
            let r = stub.recorded[0]
            #expect(r.url.absoluteString == "https://api.anthropic.com/v1/messages" && r.header("content-type") == "application/json")
            #expect(r.json["system"] as? String == "be brief")
            #expect(r.json["messages"] as? [[String: String]] == [["role": "user", "content": "hi"]])
            #expect(JS.bool(r.json["stream"]) == true && r.json["max_tokens"] as? Int == 16_000)
        }

        @Test func claudeSubscriptionTokensStreamWithBearerBetaAndSystemBlock() async throws {
            let stub = Stub { _ in .text(lines([#"data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"ok"}}"#])) }
            _ = try await collect(ClaudeAPIProvider(http: http(stub)), "sk-ant-oat01-x",
                                  messages: [ChatMessage(role: "system", content: "be brief"), ChatMessage(role: "user", content: "hi")])
            let r = stub.recorded[0]
            #expect(r.header("Authorization") == "Bearer sk-ant-oat01-x" && r.header("x-api-key") == nil)
            #expect(r.json["system"] as? [[String: String]] == [["type": "text", "text": "You are Claude Code, Anthropic's official CLI for Claude."],
                                                                ["type": "text", "text": "be brief"]])
        }

        @Test func claudeStreamErrorEventIsRedacted() async {
            let stub = Stub { _ in .text(sse([["type": "error", "error": ["message": "overloaded sk-ant-api03-x"]]])) }
            let e = await errorOf { try await collect(ClaudeAPIProvider(http: http(stub)), "sk-ant-api03-x", messages: []) }
            #expect(e?.message == "overloaded [redacted]")
        }

        @Test func classifySortsFailures() {
            let secret = "sk-secret-key"
            #expect(ProviderErrors.classify(ProviderRequestError(message: secret, status: 401)) == .auth)
            #expect(ProviderErrors.classify(ProviderRequestError(message: secret, status: 403)) == .auth)
            #expect(ProviderErrors.classify(ProviderRequestError(message: secret, status: 402)) == .quota)
            #expect(ProviderErrors.classify(ProviderRequestError(message: secret, status: 429)) == .quota)
            #expect(ProviderErrors.classify(ProviderRequestError(message: secret, status: 500)) == .unavailable)
            #expect(ProviderErrors.classify(CancellationError()) == .aborted)
            #expect(ProviderErrors.classify(URLError(.cancelled)) == .aborted)
            #expect(ProviderErrors.classify(TransportError.network) == .unavailable)
            #expect(ProviderErrors.classify(NSError(domain: "x", code: 1)) == .unavailable)
        }
    }
}
