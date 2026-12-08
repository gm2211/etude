import Foundation

struct ChatGPTError: SafeError, Equatable {
    let code: String
    let status: Int?
    init(_ code: String, _ status: Int?) {
        self.code = code
        self.status = status
    }
    init(_ code: String) { self.init(code, nil) }

    static let messages: [String: String] = [
        "storage-unavailable": "ChatGPT credentials could not be read or saved in protected storage.",
        "auth-failed": "ChatGPT sign-in could not be verified. Try again.",
        "reconnect-required": "Connect this ChatGPT account again.",
        "consent-required": "Enable ChatGPT plan access before generating.",
        "quota": "ChatGPT usage is limited. Review your usage in ChatGPT settings.",
        "unavailable": "ChatGPT is temporarily unavailable. Try again later.",
        "unsupported": "This ChatGPT request or account is not supported.",
        "invalid-response": "ChatGPT did not return a complete, valid answer.",
        "canceled": "ChatGPT request canceled.",
        "busy": "Another ChatGPT operation is active. Try again after it finishes.",
    ]
    var message: String { Self.messages[code] ?? Self.messages["unavailable"]! }

    static func http(_ status: Int) -> ChatGPTError {
        ChatGPTError(status == 401 ? "reconnect-required" : status == 429 ? "quota" : status == 403 || status == 400 ? "unsupported" : "unavailable", status)
    }

    /// Sorts a provider error payload by its code; without a known code an HTTP status decides.
    static func provider(_ value: Any?, status: Int?) -> ChatGPTError {
        let payload = JS.record(value) ?? [:]
        let error = JS.record(payload["error"]) ?? payload
        let code = (JS.present(error["code"]) ?? JS.present(error["type"])).map { $0 as? String ?? "\($0)" } ?? ""
        if ["usage_limit_reached", "rate_limit_exceeded", "insufficient_quota", "subscription_sharing_usage_limit_exceeded"].contains(code) {
            return ChatGPTError("quota", status)
        }
        if ["subscription_sharing_usage_unavailable", "server_error", "temporarily_unavailable"].contains(code) { return ChatGPTError("unavailable", status) }
        if ["insufficient_scope", "subscription_sharing_not_enabled"].contains(code) { return ChatGPTError("consent-required", status) }
        guard let status else { return ChatGPTError("invalid-response") }
        return http(status)
    }
}

/// Generation activity: observed phases and output length, never text.
struct ChatGPTProgress: Sendable, Equatable {
    let phase: String
    /// Observed assistant output text length in UTF-16 code units.
    let outputChars: Int
}

/// Reads a Responses API event stream and returns only a completed text answer (byos-chatgpt-local completedText):
/// partial, refused, failed and truncated output never becomes a result, and a stream that echoes a credential is
/// rejected before any callback sees it.
final class ChatGPTStreamReader {
    private static let phaseNames = ["starting", "generating", "receiving"]
    private static let toolTypes: Set<String> = ["function_call", "custom_tool_call", "mcp_call", "web_search_call"]
    private static let mb = 1024 * 1024

    private let secrets: [String]
    private let onProgress: ((ChatGPTProgress) -> Void)?
    private let longestSecret: Int
    private var completedItems: [Int: [String: Any]] = [:]
    private var phases: [Int: String] = [:]
    private var completedChars = 0, observedChars = 0, progressPhase = -1
    private var terminal = false
    private var observedParts: [Int: [Int: (chars: Int, deltaChars: Int, tail: String)]] = [:]
    private(set) var result: String?

    init(secrets: [String], onProgress: ((ChatGPTProgress) -> Void)?) {
        self.secrets = secrets
        self.onProgress = onProgress
        longestSecret = secrets.map(\.count).max() ?? 0
    }

    private static var invalid: ChatGPTError { ChatGPTError("invalid-response") }

    /// Reads the whole stream; the answer once `response.completed` arrives.
    static func read<S: AsyncSequence>(_ source: S, secrets: [String], onProgress: ((ChatGPTProgress) -> Void)?) async throws -> String
    where S.Element == UInt8 {
        let reader = ChatGPTStreamReader(secrets: secrets, onProgress: onProgress)
        var events = SSEEventAssembler()
        do {
            try ChatGPTError.checkCancel()
            try await SSE.forEachLine(source, strict: true, maxBytes: 16 * mb) { line in
                try ChatGPTError.checkCancel()
                if let block = events.push(line) { try reader.event(block) }
                if events.size > 2 * mb { throw invalid }
                return reader.result != nil
            }
            try ChatGPTError.checkCancel()
            if reader.result == nil, let rest = events.finish(), !JS.trim(rest).isEmpty { try reader.event(rest) }
            try ChatGPTError.checkCancel()
            guard let result = reader.result else { throw invalid }
            return result
        } catch {
            try ChatGPTError.checkCancel()
            if let e = error as? ChatGPTError { throw e }
            throw invalid
        }
    }

    private func containsSecret(_ s: String) -> Bool { secrets.contains { !$0.isEmpty && s.contains($0) } }

    private func safeValue(_ value: Any) throws {
        var pending: [Any] = [value]
        while let next = pending.popLast() {
            if let s = next as? String, containsSecret(s) { throw Self.invalid }
            if let r = next as? [String: Any] { pending.append(contentsOf: r.values) } else if let a = next as? [Any] { pending.append(contentsOf: a) }
        }
    }

    private func progress(_ phase: String) throws {
        try ChatGPTError.checkCancel()
        if terminal { return }
        progressPhase = max(progressPhase, Self.phaseNames.firstIndex(of: phase) ?? -1)
        onProgress?(ChatGPTProgress(phase: Self.phaseNames[progressPhase], outputChars: observedChars))
        try ChatGPTError.checkCancel()
    }

    private func outputIndex(_ value: Any?) throws -> Int {
        guard let d = JS.number(value), d.isFinite, d == d.rounded(), d >= 0, d < 10_000 else { throw Self.invalid }
        return Int(d)
    }

    @discardableResult
    private func observe(_ index: Int, _ contentIndex: Int, _ value: String, delta: Bool = false) throws -> Bool {
        if phases[index] == "commentary" { return false }
        var parts = observedParts[index] ?? [:]
        var part = parts[contentIndex] ?? (0, 0, "")
        if delta {
            let joined = part.tail + value
            try safeValue(joined)
            part.tail = longestSecret > 0 ? String(joined.suffix(longestSecret)) : ""
            part.deltaChars += value.utf16.count
        }
        let chars = max(part.chars, delta ? part.deltaChars : value.utf16.count)
        observedChars += chars - part.chars
        part.chars = chars
        parts[contentIndex] = part
        observedParts[index] = parts
        if observedChars > 4 * Self.mb { throw Self.invalid }
        return true
    }

    private func phase(of item: [String: Any], _ index: Int) -> String? {
        if let p = JS.present(item["phase"]) { return p as? String ?? "\(p)" }
        return phases[index]
    }

    private func observeItem(_ item: Any, _ index: Int) throws {
        guard let item = JS.record(item), item["type"] as? String == "message", item["role"] as? String == "assistant",
              let content = item["content"] as? [Any], phase(of: item, index) != "commentary" else { return }
        for (contentIndex, part) in content.enumerated() {
            if let p = JS.record(part), p["type"] as? String == "output_text", let text = p["text"] as? String {
                try observe(index, contentIndex, text)
            }
        }
    }

    private func itemText(_ item: Any, _ index: Int) throws -> [String] {
        guard let item = JS.record(item) else { throw Self.invalid }
        if let t = item["type"] as? String, Self.toolTypes.contains(t) { throw ChatGPTError("unsupported") }
        guard item["type"] as? String == "message", item["role"] as? String == "assistant" else { return [] }
        if item["status"] != nil, item["status"] as? String != "completed" { throw Self.invalid }
        guard let content = item["content"] as? [Any] else { throw Self.invalid }
        var parts: [String] = []
        for part in content {
            guard let p = JS.record(part), p["type"] as? String != "refusal" else { throw Self.invalid }
            if p["type"] as? String == "output_text", let text = p["text"] as? String { parts.append(text) }
        }
        return phase(of: item, index) == "commentary" ? [] : parts
    }

    /// One event block (its raw lines joined by LF).
    func event(_ raw: String) throws {
        try ChatGPTError.checkCancel()
        if terminal { return }
        let data = raw.split(separator: "\n", omittingEmptySubsequences: false).filter { $0.hasPrefix("data:") }
            .map { String($0.dropFirst(5).drop(while: { $0.isWhitespace })) }.joined(separator: "\n")
        if data.isEmpty || data == "[DONE]" { return }
        if data.utf16.count > 2 * Self.mb { throw Self.invalid }
        if containsSecret(data) { throw Self.invalid }
        guard let e = JS.record(JS.parse(Data(data.utf8))) else { throw Self.invalid }
        try safeValue(e)
        let type = e["type"] as? String ?? ""
        if type == "error" || type == "response.failed" || type == "response.incomplete" {
            let error = JS.record(e["error"]) ?? JS.record(JS.record(e["response"])?["error"])
            throw ChatGPTError.provider(error ?? e, status: nil)
        }
        if type == "response.created" || type == "response.in_progress" { try progress("starting"); return }
        if type == "response.output_text.delta" {
            let index = try outputIndex(e["output_index"])
            let contentIndex = try outputIndex(JS.present(e["content_index"]) ?? 0)
            guard let delta = e["delta"] as? String else { throw Self.invalid }
            if try observe(index, contentIndex, delta, delta: true) { try progress("receiving") }
            return
        }
        if type == "response.output_item.added" || type == "response.output_item.done" {
            let index = try outputIndex(e["output_index"])
            guard let item = JS.record(e["item"]) else { throw Self.invalid }
            if let p = item["phase"] as? String { phases[index] = p }
            if let t = item["type"] as? String, Self.toolTypes.contains(t) { throw ChatGPTError("unsupported") }
            if type == "response.output_item.done" {
                if completedItems[index] != nil { throw Self.invalid }
                let parts = try itemText(item, index)
                completedChars += parts.reduce(0) { $0 + $1.utf16.count }
                if completedChars > 4 * Self.mb { throw Self.invalid }
                completedItems[index] = item
                try observeItem(item, index)
                if !parts.isEmpty { try progress("receiving") }
            }
            if item["type"] as? String == "reasoning" { try progress("generating") }
            return
        }
        if type.hasPrefix("response.reasoning") { try progress("generating"); return }
        guard type == "response.completed" else { return }
        guard let response = JS.record(e["response"]), response["status"] as? String == "completed",
              !JS.truthy(response["incomplete_details"]),
              JS.present(response["output"]) == nil || response["output"] is [Any] else { throw Self.invalid }
        // A populated terminal snapshot is authoritative; for a sparse one, output_index orders the completed items.
        let items: [(Int, Any)] = (response["output"] as? [Any]).flatMap { $0.isEmpty ? nil : Array($0.enumerated()).map { ($0.offset, $0.element) } }
            ?? completedItems.sorted { $0.key < $1.key }.map { ($0.key, $0.value as Any) }
        var parts: [String] = []
        for (index, item) in items { parts += try itemText(item, index) }
        let text = parts.joined(separator: "\n")
        result = text
        if JS.trim(text).isEmpty || text.utf16.count > 4 * Self.mb || containsSecret(text) { throw Self.invalid }
        for (index, item) in items { try observeItem(item, index) }
        try progress("receiving")
        terminal = true
    }
}
