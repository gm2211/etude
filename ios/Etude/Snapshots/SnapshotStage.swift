import SwiftUI
import ChessCore

/// Deterministic screens for screenshots: `-snapshot <name> [-snapshotScheme dark|light] [-snapshotOrientation landscape|portrait]`.
///
/// The model is headless (the Opera Game, nothing read from or written to the saved game) and the data is canned:
/// the review, the AI's video script and the Ask exchange come from `Fixture`; only the engine (when the build has
/// it) and the screenshot recognizer run for real. Nothing prompts: no pasteboard, no sign-in, no narration.
@MainActor
struct SnapshotStage {
    enum Name: String, CaseIterable {
        case empty, game, review, moment, ask, lesson, play
        case playSetup = "play-setup", importSheet = "import", importConfirm = "import-confirm"
        case settingsEngine = "settings-engine", settingsAI = "settings-ai", settingsVoice = "settings-voice"
        case tabEngine = "tab-engine", tabAsk = "tab-ask", tabReview = "tab-review"
    }

    let name: Name
    let scheme: ColorScheme?

    /// The snapshot named on the command line, if any (launch arguments land in UserDefaults' argument domain).
    static let requested: SnapshotStage? = {
        let d = UserDefaults.standard
        guard let raw = d.string(forKey: "snapshot") else { return nil }
        guard let name = Name(rawValue: raw) else {
            print("snapshot: unknown name \(raw); known: \(Name.allCases.map(\.rawValue).joined(separator: " "))")
            return nil
        }
        let scheme: ColorScheme? = switch d.string(forKey: "snapshotScheme") {
        case "dark": .dark
        case "light": .light
        default: nil
        }
        return SnapshotStage(name: name, scheme: scheme)
    }()

    /// Ply of the Opera Game each position-based snapshot shows.
    private static let midGamePly = 21          // after 11. Bxb5+ Nbd7
    private static let momentPly = 18           // 9...b5, the canned review's blunder
    private static let askPly = 19              // 10. Nxb5

    func stage(_ app: AppModel, _ ui: IOSUI) async {
        GameVideo.muted = true
        AskDrawer.focusesOnOpen = false
        await Self.rotate()
        switch name {
        case .empty:
            app.loadGame(Game())
            startEngine(app)
        case .game:
            go(app, Self.midGamePly)
            startEngine(app)
        case .tabEngine:
            go(app, Self.midGamePly)
            startEngine(app)
            ui.phoneTab = .engine
        case .tabAsk:
            go(app, Self.askPly)
            signInForSnapshot()
            ui.phoneTab = .ask
        case .review:
            Fixture.install(into: app)
            go(app, 4)
            ui.phoneTab = .review
        case .tabReview:
            Fixture.install(into: app)
            go(app, Self.momentPly)
            ui.phoneTab = .review
        case .moment:
            Fixture.install(into: app)
            go(app, Self.momentPly - 4)
            try? await Task.sleep(for: .milliseconds(600))     // the move list is on screen: moving scrolls it
            go(app, Self.momentPly)
        case .ask:
            Fixture.install(into: app)
            go(app, Self.askPly)
            signInForSnapshot()
            app.ask.installForSnapshot(Fixture.askExchange, at: app.currentID)
            ui.phoneTab = .ask
        case .lesson:
            Fixture.install(into: app)
            showVideo(app)
        case .play:
            go(app, Self.midGamePly)
            app.beginPlay(PlaySetup(userSide: app.position.turn, strength: PlayStrength(elo: 1800), thinkMillis: 1000, hideEvaluation: true))
        case .playSetup:
            go(app, Self.midGamePly)
            try? await Task.sleep(for: .milliseconds(300))
            app.showPlaySetup = true
        case .importSheet:
            try? await Task.sleep(for: .milliseconds(300))
            app.importer.pgnText = SampleGames.opera
            app.openImporter(.pgn)
        case .importConfirm:
            try? await Task.sleep(for: .milliseconds(300))
            if let url = Bundle.main.url(forResource: "lichess-fantasy-green-white-07", withExtension: "jpg"),
               let image = PlatformImage.load(contentsOf: url) {
                app.stageImage(image)
            } else {
                app.showToast("The snapshot board image is missing from the app bundle.")
            }
        case .settingsEngine, .settingsAI, .settingsVoice:
            if name == .settingsAI { signInForSnapshot() }
            let tab = name == .settingsEngine ? SettingsTab.engine : name == .settingsAI ? SettingsTab.ai : SettingsTab.voice
            UserDefaults.standard.set(tab, forKey: SettingsTab.key)
            try? await Task.sleep(for: .milliseconds(300))
            app.showSettings = true
        }
    }

    /// iPadOS ignores an app's request to turn (a multitasking app follows the device), so on an iPad a landscape
    /// snapshot is drawn sideways instead (see RootView's SnapshotLandscape) and rotated back by shots.sh.
    static let padLandscape: Bool = requested != nil && UIDevice.current.userInterfaceIdiom == .pad
        && UserDefaults.standard.string(forKey: "snapshotOrientation") == "landscape"

    /// `-snapshotOrientation landscape|portrait` turns the window before staging (simctl cannot rotate a device).
    private static func rotate() async {
        if UIDevice.current.userInterfaceIdiom == .pad { return }
        let mask: UIInterfaceOrientationMask
        switch UserDefaults.standard.string(forKey: "snapshotOrientation") {
        case "landscape": mask = .landscapeRight
        case "portrait": mask = .portrait
        default: return
        }
        for _ in 0..<20 {
            if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { print("snapshot: rotate failed: \($0)") }
                try? await Task.sleep(for: .milliseconds(500))
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private func go(_ app: AppModel, _ ply: Int) {
        let line = app.game.mainline()
        app.goto(line[min(max(ply, 0), line.count - 1)])
    }

    /// The headless model keeps the engine off; these snapshots show it running (when this build has one).
    private func startEngine(_ app: AppModel) {
        app.engine.onSettingsApplied = { [weak app] in app?.refreshEngine() }
        app.engineEnabled = true
        app.refreshEngine()
    }

    /// An AI provider shown as signed in, so Ask and Settings > AI look as they do in use.
    private func signInForSnapshot() {
        AIHub.shared.installForSnapshot(.claude, account: "you@example.com",
                                        models: [LLMModel(id: "default", name: "Default model")])
    }

    /// The game video paused on a cue with marks and a caption, side panel put away as when watching.
    private func showVideo(_ app: AppModel) {
        guard let plan = app.videoPlan() else { app.showToast("No video plan."); return }
        let path = app.review.path
        let video = GameVideo(plan: plan, nodes: path, firstPly: app.game.nodes[path[1]].ply,
                              facts: app.videoFacts(plan.script), app: app)
        let cue = plan.cues.firstIndex { $0.kind == .marks && $0.reaction != nil } ?? plan.cues.count / 2
        video.presentForSnapshot(cue: cue)
        app.showInspector = false
        app.installForSnapshot(video)
    }
}
