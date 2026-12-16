import SwiftUI
import ChessCore

/// The iPhone and iPad app. The board, panel and sheets are the Mac app's views (mac/ChessLens); this target adds the
/// touch layouts, the toolbar and the iOS-only sheets.
///
/// Launch arguments `-snapshot <name> [-snapshotScheme dark|light]` put one screen on display with canned data and no
/// saved state read or written (see SnapshotStage), for `ios/scripts/shots.sh`.
@main
struct EtudeApp: App {
    @State private var model: AppModel
    @State private var ui = IOSUI()
    @Environment(\.scenePhase) private var scenePhase
    private let snapshot = SnapshotStage.requested
    /// `-verify <name>` (debug builds): see VerifyStage.
    private static var verifying: Bool {
        #if DEBUG
        VerifyStage.requested != nil
        #else
        false
        #endif
    }

    init() {
        // Writing to a dead engine must not kill the app.
        signal(SIGPIPE, SIG_IGN)
        _model = State(initialValue: AppModel(headless: SnapshotStage.requested != nil || Self.verifying))
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .environment(ui)
                .preferredColorScheme(snapshot?.scheme)
                .onOpenURL { model.handleIncomingURL($0) }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active, snapshot == nil, !Self.verifying { IncomingShare.drain(into: model) }
                }
                .task {
                    if snapshot == nil, !Self.verifying { IncomingShare.drain(into: model) }
                    if let snapshot { await snapshot.stage(model, ui) }
                    #if DEBUG
                    if let verify = VerifyStage.requested { await verify.run(model) }
                    #endif
                }
        }
        .commands { EtudeCommands(model: model, ui: ui) }
    }
}

/// UI state only the iOS layouts have.
@Observable @MainActor
final class IOSUI {
    enum PhoneTab: String, CaseIterable, Identifiable {
        case moves = "Moves", review = "Review", engine = "Engine", ask = "Ask"
        var id: String { rawValue }
    }

    /// The iPhone panel's tab.
    var phoneTab: PhoneTab = .moves
    var showAbout = false
}

extension AppModel {
    /// Files opened from Files or another app, and `etude://` links (the share extension hands items over with
    /// `etude://import?text=…` or `etude://import?url=…`). Everything goes through the confirmation card.
    func handleIncomingURL(_ url: URL) {
        if url.isFileURL { stageFile(url); return }
        if IncomingShare.handle(url, into: self) { return }
        guard url.scheme == "etude", let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return }
        if let link = items.first(where: { $0.name == "url" })?.value, let target = URL(string: link) {
            if target.isFileURL { stageFile(target) } else { stageLink(target) }
        } else if let text = items.first(where: { $0.name == "text" })?.value, !text.isEmpty {
            stageText(text)
        }
    }
}
