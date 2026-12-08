#if os(macOS)
import SwiftUI
import AppKit
import ChessCore

/// Whole-window reference screenshots of the Mac app, one per state of the iOS snapshot stage (`SnapshotStage`), so
/// the two platforms can be compared side by side:
///
///     Etude --render-window-snapshots <dir>
///
/// Like `--render-snapshots` it runs without a window on screen (activation policy `.prohibited`) on the headless
/// model with the canned review and Ask exchange. Each state is rendered for light and dark as
/// `<dir>/mac-<name>-<scheme>.png`, 1160 x 780 pt at scale 2.
///
/// The window is hosted in a real, never-shown `NSWindow` and captured with `cacheDisplay`, so AppKit-backed
/// controls (menus, text fields, scroll views) are drawn. The real `NSToolbar` and title bar cannot be captured that
/// way, so a drawn stand-in with the same title, subtitle and buttons sits above the real `MainSplit`. Sheets are
/// captured on their own and composited, hanging from the title bar, over the dimmed window. Settings tabs are the
/// tab content at its natural size under a drawn tab strip.
@MainActor
enum WindowSnapshotRunner {
    static let windowSize = CGSize(width: 1160, height: 780)
    static let titleBarHeight: CGFloat = 52

    private enum Kind { case window, sheet, settings(String) }

    private struct Shot {
        var name: String
        var kind: Kind
        /// Needs the AI provider shown as signed in (which sticks for the rest of the run, so these go last).
        var signedIn = false
        var stage: (AppModel) -> Void
    }

    private static let midGamePly = 21          // after 11. Bxb5+ Nbd7
    private static let momentPly = 18           // 9...b5, the canned review's blunder
    private static let askPly = 19              // 10. Nxb5

    static func run(into requested: String) {
        NSApplication.shared.setActivationPolicy(.prohibited)
        GameVideo.muted = true
        let dir = outputDirectory(requested)
        print("window-snapshot: writing to \(dir.path)")

        func go(_ app: AppModel, _ ply: Int) {
            let line = app.game.mainline()
            app.goto(line[min(max(ply, 0), line.count - 1)])
        }

        let shots: [Shot] = [
            Shot(name: "empty", kind: .window) { $0.loadGame(Game()) },
            Shot(name: "game", kind: .window) { go($0, midGamePly) },
            Shot(name: "review", kind: .window) { Fixture.install(into: $0); go($0, 4) },
            Shot(name: "moment", kind: .window) { Fixture.install(into: $0); go($0, momentPly) },
            Shot(name: "lesson", kind: .window) { app in
                Fixture.install(into: app)
                guard let plan = app.videoPlan() else { return }
                let path = app.review.path
                let video = GameVideo(plan: plan, nodes: path, firstPly: app.game.nodes[path[1]].ply,
                                      facts: app.videoFacts(plan.script), app: app)
                let cue = plan.cues.firstIndex { $0.kind == .marks && $0.reaction != nil } ?? plan.cues.count / 2
                video.presentForSnapshot(cue: cue)
                app.showInspector = false
                app.installForSnapshot(video)
            },
            Shot(name: "play", kind: .window) { app in
                go(app, midGamePly)
                app.beginPlay(PlaySetup(userSide: app.position.turn, strength: PlayStrength(elo: 1800), thinkMillis: 1000, hideEvaluation: true))
            },
            Shot(name: "play-setup", kind: .sheet) { go($0, midGamePly); $0.showPlaySetup = true },
            Shot(name: "import", kind: .sheet) { app in
                app.importer.pgnText = SampleGames.opera
                app.openImporter(.pgn)
            },
            Shot(name: "import-confirm", kind: .window) { app in
                guard let image = loadBoardImage() else {
                    app.pendingImport = PendingImport(status: .working("Reading board\u{2026}"), title: "Screenshot")
                    print("window-snapshot: board image not found, import-confirm shows a placeholder")
                    return
                }
                app.stageImage(image)
                let deadline = Date().addingTimeInterval(60)
                while Date() < deadline {
                    if let p = app.pendingImport {
                        if case .working = p.status {} else { break }
                    }
                    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                }
            },
            Shot(name: "settings-engine", kind: .settings(SettingsTab.engine)) { _ in },
            Shot(name: "settings-voice", kind: .settings(SettingsTab.voice)) { _ in },
            Shot(name: "ask", kind: .window, signedIn: true) { app in
                Fixture.install(into: app)
                go(app, askPly)
                app.ask.installForSnapshot(Fixture.askExchange, at: app.currentID)
            },
            Shot(name: "settings-ai", kind: .settings(SettingsTab.ai), signedIn: true) { _ in },
        ]

        var written: [String] = []
        var signedIn = false
        for shot in shots {
            if shot.signedIn && !signedIn {
                AIHub.shared.installForSnapshot(.claude, account: "you@example.com",
                                                models: [LLMModel(id: "default", name: "Default model")])
                signedIn = true
            }
            for scheme in [ColorScheme.light, .dark] {
                let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                NSApplication.shared.appearance = appearance
                let app = AppModel(headless: true)
                shot.stage(app)
                RunLoop.main.run(until: Date().addingTimeInterval(0.2))
                let image: NSImage?
                switch shot.kind {
                case .window:
                    image = capture(windowView(app, scheme), size: windowSize, appearance: appearance)
                case .sheet:
                    image = sheetOverWindow(app, shot.name, scheme, appearance)
                case .settings(let tab):
                    image = capture(settingsView(app, tab, scheme), size: nil, appearance: appearance, width: tab == SettingsTab.voice ? 480 : nil)
                }
                if let image, write(image, "mac-\(shot.name)-\(scheme == .dark ? "dark" : "light")", dir, &written) {}
                else { print("window-snapshot: could not render \(shot.name)") }
            }
        }
        written.forEach { print($0) }
    }

    // MARK: The window

    private static func windowView(_ app: AppModel, _ scheme: ColorScheme) -> AnyView {
        AnyView(
            VStack(spacing: 0) {
                TitleBarStandIn()
                MainSplit()
                    .overlay { if app.pendingImport != nil { ImportConfirmCard(inspectorWidth: app.showInspector ? 381 : 0) } }
            }
            .frame(width: windowSize.width, height: windowSize.height)
            .background(Theme.bg)
            .environment(app)
            .environment(\.colorScheme, scheme)
        )
    }

    /// The sheet's root view alone, then hung from the title bar of the dimmed window (as a Mac sheet is).
    private static func sheetOverWindow(_ app: AppModel, _ name: String, _ scheme: ColorScheme, _ appearance: NSAppearance?) -> NSImage? {
        guard let backdrop = capture(windowView(app, scheme), size: windowSize, appearance: appearance) else { return nil }
        let sheet: AnyView
        switch name {
        case "play-setup": sheet = AnyView(PlaySetupSheet())
        default: sheet = AnyView(ImportSheet())
        }
        let content = sheet.environment(app).environment(\.colorScheme, scheme)
        guard let sheetImage = capture(AnyView(content), size: nil, appearance: appearance, width: name == "play-setup" ? 380 : 700) else { return nil }
        let composed = ZStack(alignment: .top) {
            Image(nsImage: backdrop).resizable().frame(width: windowSize.width, height: windowSize.height)
            Color.black.opacity(scheme == .dark ? 0.35 : 0.22)
            Image(nsImage: sheetImage)
                .resizable()
                .frame(width: sheetImage.size.width, height: sheetImage.size.height)
                .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 10, bottomTrailingRadius: 10))
                .shadow(color: .black.opacity(0.35), radius: 18, y: 6)
                .padding(.top, titleBarHeight)
        }
        .frame(width: windowSize.width, height: windowSize.height)
        let r = ImageRenderer(content: composed)
        r.scale = 2
        return r.nsImage
    }

    // MARK: Settings

    private static func settingsView(_ app: AppModel, _ tab: String, _ scheme: ColorScheme) -> AnyView {
        let content: AnyView
        switch tab {
        case SettingsTab.engine: content = AnyView(EngineSettingsForm(settings: app.engine.settings).padding(20).frame(width: 380))
        case SettingsTab.ai: content = AnyView(AIProvidersView())
        default: content = AnyView(NarrationSettingsView().frame(width: 480).frame(minHeight: 460))
        }
        return AnyView(
            VStack(spacing: 0) {
                SettingsTabStrip(selected: tab)
                Divider()
                content
            }
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(app)
            .environment(\.colorScheme, scheme)
        )
    }

    // MARK: Capture

    /// Hosts `view` in a window that is never shown and draws it at scale 2. `size` nil lets the view's own size decide
    /// (at `width` when given).
    private static func capture(_ view: AnyView, size: CGSize?, appearance: NSAppearance?, width: CGFloat? = nil) -> NSImage? {
        let host = NSHostingView(rootView: view)
        host.appearance = appearance
        var pt = size ?? .zero
        if size == nil {
            if let width { host.frame = NSRect(x: 0, y: 0, width: width, height: 10) }
            pump(host)
            let fit = host.fittingSize
            pt = CGSize(width: width ?? max(fit.width, 100), height: max(fit.height, 100))
        }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: pt), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = appearance
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setContentSize(pt)
        host.frame = NSRect(origin: .zero, size: pt)
        // Let .task / .onAppear work and layout settle (the move list scrolls to the current move, async images load).
        for _ in 0..<6 { pump(host); RunLoop.main.run(until: Date().addingTimeInterval(0.12)) }
        let bounds = host.bounds
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(pt.width * 2), pixelsHigh: Int(pt.height * 2),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = pt
        host.cacheDisplay(in: bounds, to: rep)
        let image = NSImage(size: pt)
        image.addRepresentation(rep)
        window.contentView = nil
        return image
    }

    private static func pump(_ view: NSView) {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
    }

    private static func write(_ image: NSImage, _ name: String, _ dir: URL, _ out: inout [String]) -> Bool {
        guard let rep = image.representations.compactMap({ $0 as? NSBitmapImageRep }).first
                ?? image.tiffRepresentation.flatMap({ NSBitmapImageRep(data: $0) }),
              let png = rep.representation(using: .png, properties: [:]) else { return false }
        let url = dir.appendingPathComponent("\(name).png")
        do { try png.write(to: url); out.append(url.path); return true } catch { print("window-snapshot: could not write \(url.path): \(error)"); return false }
    }

    /// The bundled iOS snapshot's board photo, read from the BoardVision package's fixtures (not in the Mac bundle).
    private static func loadBoardImage() -> PlatformImage? {
        let rel = "Packages/BoardVision/Tests/BoardVisionTests/Fixtures/RealBoards/lichess-fantasy-green-white-07.jpg"
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let candidates = [URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(rel),
                          source.appendingPathComponent(rel)]
        for url in candidates where FileManager.default.isReadableFile(atPath: url.path) {
            if let image = PlatformImage.load(contentsOf: url) { return image }
        }
        return nil
    }

    private static func outputDirectory(_ requested: String) -> URL {
        let fm = FileManager.default
        let url = URL(fileURLWithPath: requested, isDirectory: true)
        if (try? fm.createDirectory(at: url, withIntermediateDirectories: true)) != nil, fm.isWritableFile(atPath: url.path) {
            let probe = url.appendingPathComponent(".probe")
            if fm.createFile(atPath: probe.path, contents: Data()) { try? fm.removeItem(at: probe); return url }
        }
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("etude-shots", isDirectory: true)
        try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        return tmp
    }
}

// MARK: - Stand-ins for what an offscreen window cannot draw

/// Title bar and toolbar of the main window: traffic lights, the game's title and subtitle, and the toolbar's buttons.
private struct TitleBarStandIn: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 8) {
                ForEach([Color(red: 1, green: 0.37, blue: 0.34), Color(red: 1, green: 0.74, blue: 0.18), Color(red: 0.16, green: 0.79, blue: 0.25)], id: \.self) {
                    Circle().fill($0).frame(width: 12, height: 12)
                }
            }
            .padding(.leading, 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(app.title).font(.system(size: 13, weight: .bold)).lineLimit(1)
                Text(app.subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(.leading, 22)
            Spacer(minLength: 12)
            HStack(spacing: 4) {
                ForEach(items, id: \.symbol) { item in
                    Image(systemName: item.symbol).font(.system(size: 13))
                        .frame(width: 34, height: 28)
                        .foregroundStyle(item.on ? Color.accentColor : Color.primary.opacity(item.dim ? 0.3 : 0.85))
                }
            }
            .padding(.horizontal, 6)
            .background(Color.primary.opacity(0.06), in: Capsule())
            .padding(.trailing, 14)
        }
        .frame(height: WindowSnapshotRunner.titleBarHeight)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .bottom) { Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 1) }
    }

    private var items: [(symbol: String, on: Bool, dim: Bool)] {
        [("square.and.arrow.down", false, false), ("plus", false, false), ("arrow.up.arrow.down", false, false),
         (app.playSession == nil ? "figure.fencing" : "stop.circle", false, false),
         ("cpu", app.engineEnabled, !app.engine.isAvailable), ("doc.on.doc", false, false), ("sidebar.right", app.showInspector, false)]
    }
}

/// The Settings window's toolbar-style tab strip.
private struct SettingsTabStrip: View {
    let selected: String

    var body: some View {
        HStack(spacing: 6) {
            tab("Engine", "cpu", SettingsTab.engine)
            tab("AI", "sparkles", SettingsTab.ai)
            tab("Voice", "waveform", SettingsTab.voice)
        }
        .padding(.vertical, 8).padding(.horizontal, 10)
        .frame(maxWidth: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func tab(_ title: String, _ symbol: String, _ tag: String) -> some View {
        VStack(spacing: 2) {
            Image(systemName: symbol).font(.system(size: 18))
            Text(title).font(.system(size: 11))
        }
        .frame(width: 64, height: 44)
        .foregroundStyle(tag == selected ? Color.accentColor : Color.primary.opacity(0.7))
        .background(tag == selected ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 6))
    }
}
#endif
