import Foundation
import ImageIO
import UniformTypeIdentifiers

/// What the extension pulled out of the share: one payload, ready for the inbox.
struct SharePayload: Sendable {
    var kind: ShareKind
    var data: Data
    var originalName: String?
}

/// Picks the first usable item of a share, preferring a PGN file over an image over a link over text.
@MainActor
enum ShareLoader {
    /// The longest side an image may keep. A 120 MB extension limit does not survive a decoded 12 MP photo twice.
    static let maxImageSide = 4000

    static func load(from items: [NSExtensionItem]) async -> SharePayload? {
        let providers = items.flatMap { $0.attachments ?? [] }
        if let p = await pgnFile(in: providers) { return p }
        if let p = await image(in: providers) { return p }
        if let p = await link(in: providers) { return p }
        return await text(in: providers)
    }

    // MARK: Kinds

    private static func pgnFile(in providers: [NSItemProvider]) async -> SharePayload? {
        for p in providers where p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            guard let url = await url(from: p, type: .fileURL), url.isFileURL, url.pathExtension.lowercased() == "pgn" else { continue }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url) { return SharePayload(kind: .pgn, data: data, originalName: url.lastPathComponent) }
        }
        return nil
    }

    private static func image(in providers: [NSItemProvider]) async -> SharePayload? {
        for p in providers where p.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            guard let data = await data(from: p, type: .image), let png = pngData(from: data) else { continue }
            return SharePayload(kind: .image, data: png, originalName: p.suggestedName)
        }
        return nil
    }

    private static func link(in providers: [NSItemProvider]) async -> SharePayload? {
        for p in providers where p.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            guard let url = await url(from: p, type: .url), !url.isFileURL, let data = url.absoluteString.data(using: .utf8) else { continue }
            return SharePayload(kind: .url, data: data, originalName: nil)
        }
        return nil
    }

    private static func text(in providers: [NSItemProvider]) async -> SharePayload? {
        for p in providers where p.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            guard let value = await item(from: p, type: .plainText) else { continue }
            let string: String?
            switch value {
            case let s as String: string = s
            case let d as Data: string = String(data: d, encoding: .utf8)
            case let u as URL: string = u.absoluteString
            default: string = nil
            }
            if let s = string?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty, let data = s.data(using: .utf8) {
                return SharePayload(kind: .text, data: data, originalName: nil)
            }
        }
        return nil
    }

    // MARK: Image

    /// PNG bytes of `data`, with the longest side capped at `maxImageSide`. Decodes through ImageIO's thumbnailer, which
    /// reads the file at the target size instead of the full bitmap, and applies the EXIF orientation.
    static func pngData(from data: Data, maxSide: Int = maxImageSide) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let w = (props?[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let h = (props?[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let side = max(1, min(maxSide, max(w, h) > 0 ? max(w, h) : maxSide))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceThumbnailMaxPixelSize: side,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, nil)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    // MARK: NSItemProvider, bridged for Swift 6

    private struct Box: @unchecked Sendable { let value: Any? }

    private static func item(from p: NSItemProvider, type: UTType) async -> Any? {
        let box: Box = await withCheckedContinuation { cont in
            p.loadItem(forTypeIdentifier: type.identifier, options: nil) { value, _ in cont.resume(returning: Box(value: value)) }
        }
        return box.value
    }

    private static func url(from p: NSItemProvider, type: UTType) async -> URL? {
        switch await item(from: p, type: type) {
        case let u as URL: return u
        case let d as Data: return URL(dataRepresentation: d, relativeTo: nil)
        case let s as String: return URL(string: s)
        default: return nil
        }
    }

    private static func data(from p: NSItemProvider, type: UTType) async -> Data? {
        await withCheckedContinuation { cont in
            _ = p.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in cont.resume(returning: data) }
        }
    }
}
