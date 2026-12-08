import SwiftUI
import UniformTypeIdentifiers

/// The system Paste button: reads the clipboard without iOS's "Allow Paste?" prompt (the tap is the permission).
/// A PGN or FEN goes through the confirmation card, a board screenshot through the recognizer; with the import sheet
/// open it fills the sheet instead, like the Mac's ⌘V.
struct PasteGameButton: View {
    @Environment(AppModel.self) private var app
    var iconOnly = false

    var body: some View {
        if iconOnly { paste.labelStyle(.iconOnly) } else { paste }
    }

    private var paste: some View {
        PasteButton(supportedContentTypes: [.image, .plainText, .utf8PlainText, .text, .url]) { providers in
            guard let p = providers.first else { return }
            let target = app
            if p.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                _ = p.loadDataRepresentation(for: .image) { data, _ in
                    Task { @MainActor in Self.deliver(target, image: data.flatMap(UIImage.init(data:)), text: nil) }
                }
            } else if p.hasItemConformingToTypeIdentifier(UTType.url.identifier),
                      !p.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    let text = url?.absoluteString
                    Task { @MainActor in Self.deliver(target, image: nil, text: text) }
                }
            } else {
                Self.loadText(p) { text in
                    Task { @MainActor in Self.deliver(target, image: nil, text: text) }
                }
            }
        }
        .tint(Theme.accent)
    }

    /// Reads the first text flavour the item carries as raw bytes and decodes it (UTF-8, else UTF-16).
    private static func loadText(_ p: NSItemProvider, done: @escaping @Sendable (String?) -> Void) {
        let types = p.registeredTypeIdentifiers
        guard let type = types.first(where: { UTType($0)?.conforms(to: .text) == true }) else {
            _ = p.loadObject(ofClass: String.self) { text, _ in done(text) }
            return
        }
        _ = p.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
            let text = data.flatMap { d in
                String(data: d, encoding: .utf8) ?? String(data: d, encoding: .utf16)
            }
            done(text)
        }
    }

    @MainActor private static func deliver(_ app: AppModel, image: UIImage?, text: String?) {
        let confirm = !app.showImport
        if let image {
            if confirm { app.stageImage(image) } else { app.handleImage(image) }
        } else if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if confirm { app.stageText(text) } else { app.handleText(text) }
        } else {
            app.showToast("Nothing to paste. Copy a PGN, a FEN or a board screenshot first.")
        }
    }
}
