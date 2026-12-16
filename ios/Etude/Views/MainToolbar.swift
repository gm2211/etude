import SwiftUI
import ChessCore

/// The navigation bar: the game's title and subtitle on the leading side, the Mac toolbar's actions on the trailing
/// side. In regular width (iPad) every Mac toolbar button is there; on the iPhone the main ones are, and the rest of the
/// Mac's menu commands are in the "more" menu.
struct MainToolbar: ToolbarContent {
    @Environment(AppModel.self) private var app
    @Environment(IOSUI.self) private var ui
    let wide: Bool

    var body: some ToolbarContent {
        // A plain title, not a glass button: the bar's shared capsule would squeeze it to a few letters.
        if #available(iOS 26, *) {
            ToolbarItem(placement: .topBarLeading) {
                TitleBlock(title: app.title, subtitle: app.subtitle, minWidth: wide ? 260 : 170)
            }
            .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .topBarLeading) {
                TitleBlock(title: app.title, subtitle: app.subtitle, minWidth: wide ? 260 : 170)
            }
        }
        if wide {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { app.openImporter() } label: { Label("Import", systemImage: "square.and.arrow.down") }
                    .help("Import a game, position or screenshot")
                PasteGameButton(iconOnly: true)
                Button { app.newGame() } label: { Label("New Game", systemImage: "plus") }
                    .help("Start a new game")
                Button { app.toggleFlip() } label: { Label("Flip Board", systemImage: "arrow.up.arrow.down") }
                    .help("Flip the board (F)")
                playButton
                engineToggle
                Menu {
                    Button("Copy FEN") { app.copyFEN() }
                    Button("Copy PGN") { app.copyPGN() }
                } label: { Label("Copy", systemImage: "doc.on.doc") }
                Button { app.showInspector.toggle() } label: { Label("Side Panel", systemImage: "sidebar.right") }
                    .help("Show or hide the side panel")
                Button { app.showSettings = true } label: { Label("Settings", systemImage: "gearshape") }
                moreMenu
            }
        } else {
            ToolbarItemGroup(placement: .topBarTrailing) {
                // No system Paste button here: the bar has room for three; Paste is in More and in Import.
                Button { app.openImporter() } label: { Label("Import", systemImage: "square.and.arrow.down") }
                playButton
                moreMenu
            }
        }
    }

    private var playButton: some View {
        Button { app.togglePlay() } label: {
            Label(app.playSession == nil ? "Play" : "Stop Playing", systemImage: app.playSession == nil ? "figure.fencing" : "stop.circle")
        }
        .help(app.playSession == nil ? "Continue against the engine from this position" : "Stop playing against the engine")
    }

    private var engineToggle: some View {
        @Bindable var app = app
        return Toggle(isOn: $app.engineEnabled) { Label("Engine", systemImage: "cpu") }
            .toggleStyle(.button)
            .help("Turn the engine on or off")
            .disabled(!app.engine.isAvailable)
    }

    private var moreMenu: some View {
        Menu {
            Section {
                if !wide { Button { app.newGame() } label: { Label("New Game", systemImage: "plus") } }
                Button { app.handlePasteboard() } label: { Label("Paste Game or Position", systemImage: "doc.on.clipboard") }
                Button { app.showFileImporter = true } label: { Label("Open PGN File\u{2026}", systemImage: "folder") }
                Button { app.openSetup() } label: { Label("Set Up Position\u{2026}", systemImage: "square.grid.3x3") }
            }
            Section {
                if !wide {
                    Button { app.toggleFlip() } label: { Label("Flip Board", systemImage: "arrow.up.arrow.down") }
                    Button { app.engineEnabled.toggle() } label: {
                        Label(app.engineEnabled ? "Turn Engine Off" : "Turn Engine On", systemImage: "cpu")
                    }
                    .disabled(!app.engine.isAvailable)
                }
                Button { app.showInspector = true; app.startReview() } label: { Label("Review Game", systemImage: "chart.xyaxis.line") }
                    .disabled(app.review.running)
                Button { app.openAsk() } label: { Label("Ask AI About This Position", systemImage: "sparkles") }
                    .disabled(!app.canAskAI)
            }
            if !wide {
                Section {
                    Button { app.copyFEN() } label: { Label("Copy FEN", systemImage: "doc.on.doc") }
                    Button { app.copyPGN() } label: { Label("Copy PGN", systemImage: "doc.on.doc") }
                }
            }
            Section {
                Button(role: .destructive) { app.requestClearExploredLines() } label: { Label("Clear Explored Lines", systemImage: "trash") }
                    .disabled(app.exploredCount == 0)
                Button(role: .destructive) { app.requestClearSideLines() } label: { Label("Clear All Side Lines", systemImage: "trash") }
                    .disabled(app.sideLineCount == 0)
            }
            Section {
                if !wide { Button { app.showSettings = true } label: { Label("Settings", systemImage: "gearshape") } }
                Button { ui.showAbout = true } label: { Label("About Étude", systemImage: "info.circle") }
            }
        } label: {
            Label("More", systemImage: "ellipsis.circle")
        }
    }
}

/// Title over subtitle, as the Mac window shows them.
private struct TitleBlock: View {
    let title: String
    let subtitle: String
    var minWidth: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
            if !subtitle.isEmpty {
                Text(subtitle).font(.system(size: 11.5)).foregroundStyle(Theme.ink3).lineLimit(1)
            }
        }
        .truncationMode(.tail)
        .frame(minWidth: minWidth, maxWidth: 420, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}
