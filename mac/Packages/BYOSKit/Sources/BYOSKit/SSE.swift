import Foundation

/// Incremental Server-Sent-Events reader shared by every streaming provider. Bytes are split into lines at LF
/// (a CR before it is dropped) before any decoding, so a chunk boundary in the middle of a line or of a multi-byte
/// UTF-8 character never corrupts text.
struct SSELineSplitter {
    struct InvalidUTF8: Error {}

    /// Strict mode rejects invalid UTF-8 (the ChatGPT stream's fatal decoder); otherwise it is replaced.
    let strict: Bool
    private(set) var pending: [UInt8] = []

    init(strict: Bool = false) { self.strict = strict }

    /// Feeds one byte; returns a line when it completes one.
    mutating func push(_ byte: UInt8) throws -> String? {
        guard byte == 0x0A else {
            pending.append(byte)
            return nil
        }
        defer { pending.removeAll(keepingCapacity: true) }
        return try decode(pending)
    }

    mutating func push<S: Sequence>(_ bytes: S) throws -> [String] where S.Element == UInt8 {
        var out: [String] = []
        for b in bytes { if let line = try push(b) { out.append(line) } }
        return out
    }

    /// The unterminated last line, if there is one.
    mutating func finish() throws -> String? {
        guard !pending.isEmpty else { return nil }
        defer { pending.removeAll() }
        return try decode(pending)
    }

    private func decode(_ raw: [UInt8]) throws -> String {
        let bytes = raw.last == 0x0D ? raw.dropLast() : raw[...]
        if strict {
            guard let s = String(bytes: bytes, encoding: .utf8) else { throw InvalidUTF8() }
            return s
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

enum SSE {
    enum Line: Equatable { case data(String), comment(String) }

    /// One SSE line classified (byos sse.ts parseSseLine): nil for blank lines, non-data lines, empty payloads and `[DONE]`.
    static func parseLine(_ rawLine: String) -> Line? {
        let line = JS.trim(rawLine)
        if line.isEmpty { return nil }
        if line.hasPrefix(":") { return .comment(JS.trim(String(line.dropFirst()))) }
        guard line.hasPrefix("data:") else { return nil }
        let data = JS.trim(String(line.dropFirst(5)))
        if data.isEmpty || data == "[DONE]" { return nil }
        return .data(data)
    }

    /// Reads `source` line by line; `onLine` returns true to stop early. The final unterminated line is delivered too.
    /// Returns true when stopped early.
    @discardableResult
    static func forEachLine<S: AsyncSequence>(_ source: S, strict: Bool = false, maxBytes: Int? = nil, maxLine: Int? = nil,
                                              _ onLine: (String) throws -> Bool) async throws -> Bool where S.Element == UInt8 {
        var splitter = SSELineSplitter(strict: strict)
        var total = 0
        do {
            for try await b in source {
                total += 1
                if let maxBytes, total > maxBytes { throw TransportError.tooLarge }
                if let line = try splitter.push(b) {
                    if try onLine(line) { return true }
                    if Task.isCancelled { throw CancellationError() }
                } else if let maxLine, splitter.pending.count > maxLine {
                    throw TransportError.tooLarge
                }
            }
        } catch let e as SSELineSplitter.InvalidUTF8 { throw e } catch let e as TransportError { throw e } catch {
            if error is CancellationError || error is URLError { throw HTTP.normalize(error) }
            throw error
        }
        if let last = try splitter.finish() { return try onLine(last) }
        return false
    }
}

/// Groups lines into events at blank lines; an event's text is its lines joined with LF (the ChatGPT reader's
/// `\n\n` framing).
struct SSEEventAssembler {
    private var lines: [String] = []
    private(set) var size = 0

    mutating func push(_ line: String) -> String? {
        if line.isEmpty {
            defer { lines = []; size = 0 }
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        }
        lines.append(line)
        size += line.utf8.count + 1
        return nil
    }

    mutating func finish() -> String? {
        defer { lines = []; size = 0 }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}
