import Foundation

/// Gemini (Google AI) request shaping and stream reading with no network in it; the same rules and
/// messages as `gemini.ts` in @byos/providers, checked against the same vectors
/// (../conformance/gemini.json). `GeminiClient` is the half that talks to Google.
///
/// API key only. Google keeps a Google AI Pro or Ultra plan sign-in inside its own CLI, so a plan
/// cannot be used by a third-party app. The key is billed to its Google Cloud project, and travels
/// only in the `x-goog-api-key` header, never in a URL.
public enum GeminiAPI {
    public static let apiKeyURL = URL(string: "https://aistudio.google.com/apikey")!
    public static let baseURL = URL(string: "https://generativelanguage.googleapis.com/v1beta")!
    /// Nano Banana 2, the Gemini API's current general image model.
    public static let defaultImageModel = "gemini-3.1-flash-image"
    /// The most pages of the model list that are read.
    public static let maxModelPages = 5
    /// The name in plain-English messages and in the busy rules.
    public static let provider = BusyProvider(name: "Gemini", credential: .apiKey)

    public static let declinedMessage = "Gemini declined to answer this. Try rephrasing the question."
    public static let chooseModelMessage = "Choose a Gemini model first."
    public static let missingKeyMessage = "Add your Gemini API key in Settings."
    public static let redirectMessage = "Gemini sent this request somewhere else, which this app does not allow."

    /// One turn of a conversation; the same shape ChatGPT's request helpers take.
    public typealias Turn = ChatGPTResponses.Turn

    // MARK: Thinking

    /// Gemini's thinking level for a chosen effort. `none`, nil and anything else leave the model's
    /// own default (nil).
    public static func thinkingLevel(effort: String?) -> String? {
        switch effort {
        case "minimal", "low": return "LOW"
        case "medium": return "MEDIUM"
        case "high", "xhigh", "max", "ultra": return "HIGH"
        default: return nil
        }
    }

    // MARK: Model ids and URLs

    private static func isASCIIAlnum(_ scalar: Unicode.Scalar) -> Bool {
        (scalar.value >= 48 && scalar.value <= 57) || (scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 97 && scalar.value <= 122)
    }

    private static func isLowerAlnum(_ scalar: Unicode.Scalar) -> Bool {
        (scalar.value >= 48 && scalar.value <= 57) || (scalar.value >= 97 && scalar.value <= 122)
    }

    /// True when `text` is `first` followed by up to `maxRest` characters each passing `rest`.
    private static func hasShape(
        _ text: String, maxRest: Int, first: (Unicode.Scalar) -> Bool, rest: (Unicode.Scalar) -> Bool
    ) -> Bool {
        let scalars = Array(text.unicodeScalars)
        guard let head = scalars.first, first(head), scalars.count <= maxRest + 1 else { return false }
        return scalars.dropFirst().allSatisfy(rest)
    }

    private static func withoutModelsPrefix(_ id: String) -> String {
        id.hasPrefix("models/") ? String(id.dropFirst("models/".count)) : id
    }

    /// `models/gemini-3-flash` or ` gemini-3-flash ` to the bare id; nil for anything not shaped like
    /// an id (letters, digits, `.`, `_`, `-`, up to 128 characters).
    public static func modelID(_ model: String) -> String? {
        let id = withoutModelsPrefix(model.trimmingCharacters(in: .whitespacesAndNewlines))
        let valid = hasShape(id, maxRest: 127, first: isASCIIAlnum) { isASCIIAlnum($0) || $0 == "." || $0 == "_" || $0 == "-" }
        return valid ? id : nil
    }

    /// The streaming chat URL for `model`. Throws a 400 `GeminiError` for a model that is not an id.
    public static func chatURL(model: String) throws -> URL {
        guard let id = modelID(model) else { throw GeminiError(status: 400, message: chooseModelMessage) }
        return URL(string: "\(baseURL.absoluteString)/models/\(id):streamGenerateContent?alt=sse")!
    }

    /// The image URL for `model` (the default image model when nil). Throws a 400 `GeminiError` for an
    /// id that is not lowercase letters, digits, `.` and `-`.
    public static func imageURL(model: String?) throws -> URL {
        let id = withoutModelsPrefix(model ?? defaultImageModel)
        guard hasShape(id, maxRest: 99, first: isLowerAlnum, rest: { isLowerAlnum($0) || $0 == "." || $0 == "-" }) else {
            throw GeminiError(status: 400, message: "Invalid model.")
        }
        return URL(string: "\(baseURL.absoluteString)/models/\(id):generateContent")!
    }

    /// The model list URL; `pageToken` is the previous page's `nextPageToken`.
    public static func modelsURL(pageToken: String? = nil) -> URL {
        var text = "\(baseURL.absoluteString)/models?pageSize=1000"
        if let pageToken, !pageToken.isEmpty {
            // JavaScript's encodeURIComponent leaves these alone.
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.!~*'()")
            text += "&pageToken=" + (pageToken.addingPercentEncoding(withAllowedCharacters: allowed) ?? pageToken)
        }
        return URL(string: text)!
    }

    // MARK: Request bodies

    /// The `streamGenerateContent` body. System turns become `systemInstruction` (joined by a blank
    /// line), assistant turns the `model` role, `webSearch` Google's own search tool, and a chosen
    /// effort `thinkingConfig`. Nothing is added for what was not asked for.
    public static func chatBody(turns: [Turn], webSearch: Bool = false, effort: String? = nil) -> [String: Any] {
        let system = turns.filter { $0.role == .system }.map(\.content).joined(separator: "\n\n")
        var body: [String: Any] = [
            "contents": turns.filter { $0.role != .system }.map { turn -> [String: Any] in
                ["role": turn.role == .assistant ? "model" : "user", "parts": [["text": turn.content]]]
            },
        ]
        if !system.isEmpty { body["systemInstruction"] = ["parts": [["text": system]]] }
        if webSearch { body["tools"] = [["googleSearch": [String: Any]()]] }
        if let level = thinkingLevel(effort: effort) { body["generationConfig"] = ["thinkingConfig": ["thinkingLevel": level]] }
        return body
    }

    /// The image `generateContent` body. The ratio goes under `imageConfig`, as written ("16:9"):
    /// `responseFormat` is an enum that Google refuses it in. Throws a 400 `GeminiError` for an empty
    /// prompt or a ratio that is not `W:H` of one or two digits each.
    public static func imageBody(prompt: String, aspectRatio: String? = nil) throws -> [String: Any] {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw GeminiError(status: 400, message: "A prompt is required.")
        }
        var config: [String: Any] = ["responseModalities": ["IMAGE"]]
        if let aspectRatio {
            guard isAspectRatio(aspectRatio) else { throw GeminiError(status: 400, message: "Invalid aspect ratio.") }
            config["imageConfig"] = ["aspectRatio": aspectRatio]
        }
        return ["contents": [["parts": [["text": prompt]]]], "generationConfig": config]
    }

    static func isAspectRatio(_ text: String) -> Bool {
        let sides = text.split(separator: ":", omittingEmptySubsequences: false)
        return sides.count == 2 && sides.allSatisfy { !$0.isEmpty && $0.count <= 2 && $0.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 } }
    }

    // MARK: Errors

    /// Google answers an invalid or expired key with HTTP 400 whose ErrorInfo `reason` starts
    /// `API_KEY_`, not 401. Returns 401 for that, so it reads as a rejected key; every other answer
    /// keeps its status.
    public static func status(for status: Int, body: Data) -> Int {
        guard status == 400,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let details = (object["error"] as? [String: Any])?["details"] as? [Any]
        else { return status }
        let rejected = details.contains { detail in
            guard let reason = (detail as? [String: Any])?["reason"] as? String else { return false }
            return reason.hasPrefix("API_KEY_")
        }
        return rejected ? 401 : status
    }

    /// An error's message from a response body: `error` as a string, or `error.message`; trimmed, nil if empty.
    static func errorText(_ object: [String: Any]) -> String? {
        if let text = object["error"] as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let message = (object["error"] as? [String: Any])?["message"] as? String {
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    static func redact(_ text: String, key: String?) -> String {
        guard let key, !key.isEmpty else { return text }
        return text.replacingOccurrences(of: key, with: "[redacted]")
    }

    // MARK: Models

    /// One row of the model picker.
    public struct Model: Equatable, Sendable {
        public var id: String
        public var name: String
        /// `["low", "medium", "high"]` for a model that thinks, else empty.
        public var reasoningEfforts: [String]
        public init(id: String, name: String, reasoningEfforts: [String] = []) {
            self.id = id
            self.name = name
            self.reasoningEfforts = reasoningEfforts
        }
    }

    /// Id words that mark a model as image, video, audio, embedding or moderation rather than text
    /// chat; the same list as the TypeScript catalog's `isChatModel`.
    static let nonChatWords: Set<String> = [
        "imagine", "image", "video", "embed", "embedding", "tts", "whisper", "dall", "moderation", "transcribe",
        "sora", "realtime", "audio", "speech", "imagen", "banana", "veo", "lyria",
    ]

    /// False for ids of models that cannot answer a chat request.
    public static func isChatModel(_ id: String) -> Bool {
        let words = id.lowercased().split { character in
            !(character.isASCII && (character.isLetter || character.isNumber))
        }
        return !words.contains { nonChatWords.contains(String($0)) }
    }

    /// One page of `GET /models` rows to picker rows: chat-capable only (`generateContent`), repeats
    /// dropped (`seen` carries ids across pages), ids without `models/`. Unsorted.
    public static func parseModels(_ rows: Any?, seen: inout Set<String>) -> [Model] {
        guard let rows = rows as? [Any] else { return [] }
        var models: [Model] = []
        for case let row as [String: Any] in rows {
            guard let name = row["name"] as? String else { continue }
            let id = withoutModelsPrefix(name)
            guard hasShape(id, maxRest: 127, first: isASCIIAlnum, rest: { isASCIIAlnum($0) || $0 == "." || $0 == "_" || $0 == "-" }),
                  !seen.contains(id), isChatModel(id),
                  let methods = row["supportedGenerationMethods"] as? [Any],
                  methods.contains(where: { ($0 as? String) == "generateContent" })
            else { continue }
            seen.insert(id)
            let display = (row["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            models.append(Model(
                id: id,
                name: display.flatMap { $0.isEmpty ? nil : $0 } ?? ModelNames.friendly(id),
                reasoningEfforts: (row["thinking"] as? Bool) == true ? ["low", "medium", "high"] : []
            ))
        }
        return models
    }

    /// The leading version of an id: `gemini-3.6-flash` is [3, 6]; no digits is [].
    static func version(of id: String) -> [Double] {
        let characters = Array(id.unicodeScalars)
        guard let start = characters.firstIndex(where: { $0.value >= 48 && $0.value <= 57 }) else { return [] }
        func isDigit(_ index: Int) -> Bool { index < characters.count && characters[index].value >= 48 && characters[index].value <= 57 }
        var parts: [Double] = []
        var index = start
        while true {
            var text = ""
            while isDigit(index) { text.unicodeScalars.append(characters[index]); index += 1 }
            parts.append(Double(text) ?? 0)
            if index < characters.count, characters[index] == ".", isDigit(index + 1) { index += 1 } else { break }
        }
        return parts
    }

    /// Preview and experimental builds come after the stable model of the same version.
    static func isPrerelease(_ id: String) -> Bool {
        id.split(separator: "-", omittingEmptySubsequences: false).contains { $0 == "preview" || $0 == "exp" || $0 == "experimental" }
    }

    /// Newest first: the version leads (3.6 before 2.5, `gemini-4-x` before both); within a version a
    /// stable id precedes its preview or exp build; the rest keep Google's order.
    public static func sortModels(_ models: [Model]) -> [Model] {
        models.enumerated()
            .map { (index: $0.offset, model: $0.element, version: version(of: $0.element.id), pre: isPrerelease($0.element.id) ? 1 : 0) }
            .sorted { a, b in
                for position in 0..<max(a.version.count, b.version.count) {
                    let left = position < a.version.count ? a.version[position] : -1
                    let right = position < b.version.count ? b.version[position] : -1
                    if left != right { return left > right }
                }
                if a.pre != b.pre { return a.pre < b.pre }
                return a.index < b.index
            }
            .map(\.model)
    }

    // MARK: Images

    /// One generated image.
    public struct Image: Equatable, Sendable {
        public var mime: String
        public var base64: String
        public init(mime: String, base64: String) {
            self.mime = mime
            self.base64 = base64
        }
        /// The picture's bytes.
        public var data: Data? { Data(base64Encoded: base64) }
    }

    /// The final image of one `generateContent` answer: the last png, jpeg, webp or gif part that is
    /// not an interim thought (`inlineData` or `inline_data`).
    public static func finalImage(in payload: Any?) -> Image? {
        let candidates = (payload as? [String: Any])?["candidates"] as? [Any]
        let parts = ((candidates?.first as? [String: Any])?["content"] as? [String: Any])?["parts"] as? [Any]
        var found: Image?
        for case let part as [String: Any] in parts ?? [] {
            if (part["thought"] as? Bool) == true { continue }
            let camel = part["inlineData"] as? [String: Any]
            let snake = part["inline_data"] as? [String: Any]
            guard let mime = (camel?["mimeType"] ?? snake?["mime_type"]) as? String,
                  let data = (camel?["data"] ?? snake?["data"]) as? String,
                  ["image/png", "image/jpeg", "image/webp", "image/gif"].contains(mime),
                  !data.isEmpty,
                  data.unicodeScalars.allSatisfy({ isASCIIAlnum($0) || $0 == "+" || $0 == "/" || $0 == "=" })
            else { continue }
            found = Image(mime: mime, base64: data)
        }
        return found
    }
}

// MARK: - Events, errors and the stream reader

/// What a Gemini chat stream produces.
public enum GeminiEvent: Equatable, Sendable {
    case text(String)
    /// A thinking summary; not part of the answer.
    case reasoning(String)
    /// A query Google ran for web search.
    case search(String)
    case source(url: String, title: String)
    /// Cumulative token counts, sent once from the last chunk. Output counts thinking too.
    case usage(inputTokens: Int?, outputTokens: Int?)
    case done
}

/// A Gemini failure. `message` is one sentence a person can act on and never holds the key or the
/// provider's raw body.
public struct GeminiError: LocalizedError, Equatable, Sendable {
    /// The HTTP status after the rule that turns Google's 400 invalid-key answer into 401; 200 for a
    /// failure reported inside a stream, 429 when the provider stayed busy.
    public let status: Int
    public let message: String
    public init(status: Int, message: String) {
        self.status = status
        self.message = message
    }
    /// True when Google refused the key (or none was set): send the person to Settings to fix it.
    public var isBadKey: Bool { status == 401 }
    public var errorDescription: String? { message }
}

/// Splits a byte stream into lines across chunks (`\n` or `\r\n`), decoding each whole line as UTF-8,
/// so a character cut between two chunks is never mangled.
public struct SSELineBuffer: Sendable {
    private var pending = Data()
    public init() {}

    public mutating func append(_ chunk: Data) -> [String] {
        pending.append(chunk)
        var lines: [String] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            lines.append(Self.decode(pending[pending.startIndex..<newline]))
            pending = Data(pending[pending.index(after: newline)...])
        }
        return lines
    }

    /// What is left when the stream ends: a last line with no newline.
    public mutating func finish() -> [String] {
        defer { pending = Data() }
        return pending.isEmpty ? [] : [Self.decode(pending)]
    }

    private static func decode(_ bytes: Data) -> String {
        var bytes = bytes
        if bytes.last == 0x0D { bytes.removeLast() }
        return String(decoding: bytes, as: UTF8.self)
    }
}

extension GeminiAPI {
    /// Reads a `streamGenerateContent?alt=sse` answer one line at a time, with the same rules as the
    /// TypeScript adapter: thoughts are `reasoning`, searches and sources are reported once each
    /// (sources only for http and https), usage is one event from the last chunk, and an answer with no
    /// text is an error (a refusal says so in plain words).
    public struct StreamReader: Sendable {
        private let key: String?
        private var wroteText = false
        private var declined = false
        private var usage: (input: Int?, candidates: Int?, thoughts: Int?)?
        private var queries = Set<String>()
        private var urls = Set<String>()

        /// `key` is scrubbed from any error text.
        public init(key: String? = nil) {
            self.key = key
        }

        private static let declinedFinishReasons: Set<String> = ["SAFETY", "PROHIBITED_CONTENT", "BLOCKLIST", "SPII", "RECITATION"]

        private static func truthy(_ value: Any?) -> Bool {
            switch value {
            case nil, is NSNull: return false
            case let flag as Bool: return flag
            case let text as String: return !text.isEmpty
            case let number as NSNumber: return number.doubleValue != 0
            default: return true
            }
        }

        private static func count(_ value: Any?) -> Int? {
            guard let number = value as? NSNumber, !(value is Bool), number.doubleValue.isFinite, number.doubleValue >= 0 else { return nil }
            // nil, not a crash, for a count no Int can hold.
            return Int(exactly: number.doubleValue.rounded(.down))
        }

        /// Takes one SSE line and returns the events it holds. Throws when the stream reports an error.
        public mutating func consume(_ line: String) throws -> [GeminiEvent] {
            let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("data:") else { return [] }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !payload.isEmpty, payload != "[DONE]",
                  let data = payload.data(using: .utf8),
                  let chunk = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { return [] }
            if Self.truthy(chunk["error"]) {
                let text = GeminiAPI.errorText(chunk).map { GeminiAPI.redact($0, key: key) }
                throw GeminiError(status: 200, message: text ?? "Gemini stopped with an error.")
            }
            if let reason = (chunk["promptFeedback"] as? [String: Any])?["blockReason"] as? String,
               !reason.isEmpty, reason != "BLOCK_REASON_UNSPECIFIED" {
                declined = true
            }
            if let metadata = chunk["usageMetadata"] as? [String: Any] {
                usage = (Self.count(metadata["promptTokenCount"]), Self.count(metadata["candidatesTokenCount"]), Self.count(metadata["thoughtsTokenCount"]))
            }
            guard let candidate = (chunk["candidates"] as? [Any])?.first as? [String: Any] else { return [] }
            if let finish = candidate["finishReason"] as? String, Self.declinedFinishReasons.contains(finish) { declined = true }
            var events: [GeminiEvent] = []
            let parts = (candidate["content"] as? [String: Any])?["parts"] as? [Any] ?? []
            for case let part as [String: Any] in parts {
                guard let text = part["text"] as? String, !text.isEmpty else { continue }
                if (part["thought"] as? Bool) == true {
                    events.append(.reasoning(text))
                } else {
                    wroteText = true
                    events.append(.text(text))
                }
            }
            let grounding = candidate["groundingMetadata"] as? [String: Any]
            if let searches = grounding?["webSearchQueries"] as? [Any] {
                for case let query as String in searches {
                    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, queries.insert(query).inserted else { continue }
                    events.append(.search(String(trimmed.prefix(400))))
                }
            }
            if let chunks = grounding?["groundingChunks"] as? [Any] {
                for case let item as [String: Any] in chunks {
                    let web = item["web"] as? [String: Any]
                    guard let uri = web?["uri"] as? String, uri.lowercased().hasPrefix("http://") || uri.lowercased().hasPrefix("https://"),
                          urls.insert(uri).inserted
                    else { continue }
                    let title = (web?["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    events.append(.source(url: uri, title: title.flatMap { $0.isEmpty ? nil : $0 } ?? uri))
                }
            }
            return events
        }

        /// The events that close the stream (usage, then done); throws the plain-words error when no
        /// answer text arrived.
        public func finish() throws -> [GeminiEvent] {
            guard wroteText else {
                throw GeminiError(status: 200, message: declined ? GeminiAPI.declinedMessage : ProviderErrors.emptyResponse(GeminiAPI.provider))
            }
            var events: [GeminiEvent] = []
            if let usage {
                events.append(.usage(
                    inputTokens: usage.input,
                    outputTokens: usage.candidates == nil && usage.thoughts == nil ? nil : (usage.candidates ?? 0).addingReportingOverflow(usage.thoughts ?? 0).partialValue
                ))
            }
            events.append(.done)
            return events
        }
    }
}
