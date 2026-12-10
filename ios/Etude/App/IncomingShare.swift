import Foundation

/// How a share-extension item is staged in the app. Each case is one of the entry points a paste or a drop uses, so the
/// user gets the same import confirmation card.
enum ShareRoute: Equatable {
    case text(String)
    case link(URL)
    case file(URL)
    case image(Data)
    case invalid

    /// Decides the staging path for an inbox item; `payload` is its payload file.
    static func route(_ manifest: ShareManifest, payload: URL) -> ShareRoute {
        switch manifest.kind {
        case .pgn:
            return .file(payload)
        case .image:
            guard let data = try? Data(contentsOf: payload), !data.isEmpty else { return .invalid }
            return .image(data)
        case .text:
            guard let data = try? Data(contentsOf: payload), let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return .invalid }
            return .text(text)
        case .url:
            guard let data = try? Data(contentsOf: payload),
                  let string = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let url = URL(string: string), url.scheme != nil else { return .invalid }
            return .link(url)
        }
    }
}

/// Items the share extension left in the App Group inbox.
@MainActor
enum IncomingShare {
    /// `etude://import?id=<uuid>`: stages that item (or, with no id, whatever is waiting). False when the URL is not one.
    @discardableResult
    static func handle(_ url: URL, into model: AppModel) -> Bool {
        guard url.scheme == "etude", url.host == "import",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let id = items.first(where: { $0.name == "id" })?.value else { return false }
        drain(into: model, only: id)
        return true
    }

    /// Stages what is waiting and deletes it. Several items waiting at once is rare; the card holds one import, so the
    /// newest wins and the rest are discarded.
    static func drain(into model: AppModel, only id: String? = nil) {
        guard let dir = ShareInbox.directory(create: false), FileManager.default.fileExists(atPath: dir.path) else { return }
        var waiting = ShareInbox.pending(in: dir)
        if let id {
            guard let m = ShareInbox.manifest(id: id, in: dir) else { return }
            waiting = [m]
        }
        guard let newest = waiting.last else { return }
        let route = ShareRoute.route(newest, payload: ShareInbox.payloadURL(newest, in: dir))
        // Staging reads synchronously (file, text) or copies into memory (image) before the files go.
        stage(route, into: model)
        for m in waiting { ShareInbox.remove(m, in: dir) }
    }

    private static func stage(_ route: ShareRoute, into model: AppModel) {
        switch route {
        case .text(let text): model.stageText(text)
        case .link(let url): model.stageLink(url)
        case .file(let url): model.stageFile(url)
        case .image(let data):
            if let image = PlatformImage(data: data) { model.stageImage(image) } else { model.showToast("That image could not be read.") }
        case .invalid: model.showToast("That share could not be read.")
        }
    }
}
