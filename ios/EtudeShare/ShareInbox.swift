import Foundation

/// What the share extension leaves for the app in the App Group container: `Inbox/<id>.<ext>` (the payload) next to
/// `Inbox/<id>.json` (a `ShareManifest`). Compiled into both the app and the extension.
enum ShareKind: String, Codable, Sendable {
    case image, pgn, text, url

    /// File extension of the payload file.
    var fileExtension: String {
        switch self {
        case .image: "png"
        case .pgn: "pgn"
        case .text: "txt"
        case .url: "url"
        }
    }
}

struct ShareManifest: Codable, Equatable, Sendable {
    var id: String
    var kind: ShareKind
    /// The shared item's own file name, when it had one.
    var originalName: String?
    var created: Date
}

enum ShareInbox {
    static let groupID = "group.app.chesslens.Etude"
    /// Entries nobody picked up in this long are dropped.
    static let maxAge: TimeInterval = 24 * 3600

    /// `Inbox` in the App Group container, created on demand. Nil when the group is not provisioned.
    static func directory(create: Bool = true) -> URL? {
        guard let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) else { return nil }
        let dir = base.appendingPathComponent("Inbox", isDirectory: true)
        if create { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        return dir
    }

    static func payloadURL(_ m: ShareManifest, in dir: URL) -> URL {
        dir.appendingPathComponent("\(m.id).\(m.kind.fileExtension)")
    }

    static func manifestURL(id: String, in dir: URL) -> URL {
        dir.appendingPathComponent("\(id).json")
    }

    /// Stores one item. The payload goes first and the manifest last, so a manifest always has its payload.
    @discardableResult
    static func write(kind: ShareKind, payload: Data, originalName: String? = nil, in dir: URL) throws -> ShareManifest {
        let m = ShareManifest(id: UUID().uuidString.lowercased(), kind: kind, originalName: originalName, created: Date())
        try payload.write(to: payloadURL(m, in: dir), options: .atomic)
        try encoder.encode(m).write(to: manifestURL(id: m.id, in: dir), options: .atomic)
        return m
    }

    /// Everything waiting, oldest first. Entries older than `maxAge` or without a payload are removed on the way.
    static func pending(in dir: URL, now: Date = Date()) -> [ShareManifest] {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        var found: [ShareManifest] = []
        for f in files where f.pathExtension == "json" {
            guard let data = try? Data(contentsOf: f), let m = try? decoder.decode(ShareManifest.self, from: data) else {
                try? FileManager.default.removeItem(at: f)
                continue
            }
            if now.timeIntervalSince(m.created) > maxAge || !FileManager.default.fileExists(atPath: payloadURL(m, in: dir).path) {
                remove(m, in: dir)
            } else {
                found.append(m)
            }
        }
        return found.sorted { $0.created < $1.created }
    }

    static func manifest(id: String, in dir: URL) -> ShareManifest? {
        guard let data = try? Data(contentsOf: manifestURL(id: id, in: dir)) else { return nil }
        return try? decoder.decode(ShareManifest.self, from: data)
    }

    static func remove(_ m: ShareManifest, in dir: URL) {
        try? FileManager.default.removeItem(at: payloadURL(m, in: dir))
        try? FileManager.default.removeItem(at: manifestURL(id: m.id, in: dir))
    }

    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        return e
    }

    private static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }
}
