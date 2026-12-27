import SwiftUI
import UniformTypeIdentifiers
import ChessCore

struct ContentView: View {
    @Environment(AppModel.self) private var app
    @FocusState private var focused: Bool
    /// The side panel's width, kept across launches. Clamped on use: the window may have shrunk since.
    @AppStorage("inspector.width") private var inspectorStored: Double = ContentView.defaultInspector
    static let minInspector: CGFloat = 320
    static let defaultInspector: Double = 380

    private func inspectorWidth(in total: CGFloat) -> CGFloat {
        min(max(CGFloat(inspectorStored), Self.minInspector), max(Self.minInspector, total * 0.5))
    }

    var body: some View {
        @Bindable var app = app
        GeometryReader { geo in
            let w = inspectorWidth(in: geo.size.width)
            HStack(spacing: 0) {
                BoardColumn()
                    .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.bg)
                if app.showInspector {
                    InspectorResizeHandle(width: $inspectorStored, range: Double(Self.minInspector)...Double(max(Self.minInspector, geo.size.width * 0.5)),
                                          fallback: Self.defaultInspector)
                        .zIndex(1)
                    InspectorView()
                        .frame(width: w)
                        .frame(maxHeight: .infinity)
                        .transition(.move(edge: .trailing))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .animation(.easeOut(duration: 0.2), value: app.showInspector)
            .navigationTitle(app.title)
            .navigationSubtitle(app.subtitle)
            .toolbar { toolbar }
            .sheet(isPresented: $app.showImport) { ImportSheet() }
            .alert("Clear \(app.exploredCount) explored moves?", isPresented: $app.confirmClearExplored) {
                Button("Clear", role: .destructive) { app.clearExploredLines() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes the lines you played yourself. The game and its own variations stay.")
            }
            .alert("Remove all side lines?", isPresented: $app.confirmClearSideLines) {
                Button("Remove", role: .destructive) { app.clearSideLines() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes every branch off the main game line, including variations that came with the imported game.")
            }
            .sheet(isPresented: $app.showPlaySetup, onDismiss: { focused = true }, content: { PlaySetupSheet() })
            .fileImporter(isPresented: $app.showFileImporter, allowedContentTypes: ImportSheet.pgnTypes) { result in
                if case .success(let url) = result { app.handleFileURL(url) }
            }
            .onDrop(of: [.fileURL, .image, .url, .plainText], isTargeted: $app.isDropTargeted) { providers in handleDrop(providers) }
            .overlay { if app.isDropTargeted { dropOverlay } }
            .overlay { if app.pendingImport != nil { ImportConfirmCard(inspectorWidth: app.showInspector ? inspectorShownWidth + 1 : 0) } }
            .overlay(alignment: .bottom) { toast }
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .onKeyPress(phases: [.down, .repeat]) { press in handleKey(press) }
            .onAppear { focused = true; PasteMonitor.install(app) }
            .onChange(of: app.showImport) { _, shown in if !shown { focused = true } }
            .onChange(of: app.ask.isOpen) { _, open in if !open { focused = true } }       // arrow keys work again
    }

    /// Last width the panel was laid out at, for the import card's offset.
    private var inspectorShownWidth: CGFloat { min(max(CGFloat(inspectorStored), Self.minInspector), 1200) }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        @Bindable var app = app
        ToolbarItemGroup(placement: .primaryAction) {
            Button { app.openImporter() } label: { Label("Import", systemImage: "square.and.arrow.down") }
                .help("Import a game, position or screenshot")
            Button { app.newGame() } label: { Label("New Game", systemImage: "plus") }
                .help("Start a new game")
            Button { app.toggleFlip() } label: { Label("Flip Board", systemImage: "arrow.up.arrow.down") }
                .help("Flip the board (F)")
            Button { app.togglePlay() } label: {
                Label(app.playSession == nil ? "Play" : "Stop Playing", systemImage: app.playSession == nil ? "figure.fencing" : "stop.circle")
            }
            .help(app.playSession == nil ? "Continue against the engine from this position" : "Stop playing against the engine")
            Toggle(isOn: $app.engineEnabled) { Label("Engine", systemImage: "cpu") }
                .help("Turn the engine on or off")
                .disabled(!app.engine.isAvailable)
            Menu {
                Button("Copy FEN") { app.copyFEN() }
                Button("Copy PGN") { app.copyPGN() }
            } label: { Label("Copy", systemImage: "doc.on.doc") }
                .help("Copy the position or game")
            Button { app.showInspector.toggle() } label: { Label("Inspector", systemImage: "sidebar.right") }
                .help("Show or hide the side panel")
        }
    }

    // MARK: Pieces

    private var toast: some View {
        Group {
            if let t = app.toastText {
                Text(t)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(Theme.bg)
                    .padding(.horizontal, 16).padding(.vertical, 9)
                    .background(Theme.ink, in: RoundedRectangle(cornerRadius: 6))
                    .shadow(color: .black.opacity(0.2), radius: 8, y: 3)
                    .padding(.bottom, 22)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .accessibilityAddTraits(.updatesFrequently)
            }
        }
        .animation(.easeOut(duration: 0.2), value: app.toastText)
    }

    private var dropOverlay: some View {
        ZStack {
            Theme.accentSoft.opacity(0.7)
            VStack(spacing: 8) {
                Image(systemName: "square.and.arrow.down.on.square").font(.system(size: 34))
                Text("Drop a game, position, screenshot or link").font(.display(24))
            }
            .foregroundStyle(Theme.ink)
            .padding(30)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.accent, style: StrokeStyle(lineWidth: 1.5, dash: [6, 5])))
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    // MARK: Input

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        if app.pendingImport != nil { return .ignored }       // the confirmation card owns the keyboard
        // ⌥↑ / ⌥↓ pick the previous/next alternative at the current move's fork (↑/↓ alone go to first/last).
        if press.modifiers.contains(.option), !press.modifiers.contains(.command), !press.modifiers.contains(.control),
           press.key == .upArrow || press.key == .downArrow {
            app.cycleBranch(press.key == .upArrow ? -1 : 1)
            return .handled
        }
        if press.modifiers.contains(.command) || press.modifiers.contains(.control) || press.modifiers.contains(.option) { return .ignored }
        // While a lesson plays, Space / ← / → / Esc drive it; other keys (↑, ↓, F) keep their usual meaning and
        // navigating with them ends the lesson.
        if let v = app.video {
            switch press.key {
            case .space: v.togglePlay(); return .handled
            case .leftArrow: v.previous(); return .handled
            case .rightArrow: v.next(); return .handled
            case .escape: app.closeLesson(); return .handled
            default: break
            }
        }
        if let p = app.lessonPlayer {
            switch press.key {
            case .space: p.togglePlay(); return .handled
            case .leftArrow: p.previous(); return .handled
            case .rightArrow: p.next(); return .handled
            case .escape: app.closeLesson(); return .handled
            default: break
            }
        }
        switch press.key {
        case .escape:
            guard app.lessonFocus != nil else { return .ignored }
            app.clearLessonFocus()
        case .leftArrow: app.back()
        case .rightArrow: app.forward()
        case .upArrow, .home: app.first()
        case .downArrow, .end: app.last()
        default:
            if press.characters.lowercased() == "f" { app.toggleFlip() } else { return .ignored }
        }
        return .handled
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        DropLoader.load(providers) { app.handleDropped($0) }
    }
}

// MARK: - Board column

struct BoardColumn: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(spacing: 12) {
            GeometryReader { geo in
                let side = max(160, min(geo.size.height - (app.video == nil ? 0 : VideoChrome.bannerHeight + 6), geo.size.width - BoardStage.barWidth - BoardStage.gap))
                BoardStage(side: side)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if app.video == nil { NavigationRow() }
            if let session = app.playSession { PlayBanner(session: session) }
            if let v = app.video, !app.hidesEvaluation {
                VideoCaptionStrip(video: v).frame(maxWidth: 680)
                VideoPlayerBar(video: v)
            }
            else if let p = app.lessonPlayer, !app.hidesEvaluation { LessonPlayerBar(player: p) } else { LessonCaption() }
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 16)
    }
}

/// The eval bar and the board (with the video's overlay on it), as the board column lays them out.
struct BoardStage: View {
    @Environment(AppModel.self) private var app
    let side: CGFloat
    static let barWidth: CGFloat = 26
    static let gap: CGFloat = 10

    var body: some View {
        VStack(spacing: 6) {
            if let v = app.video, !app.hidesEvaluation {
                // Directly above the board, same width, always reserved while the video is open.
                VideoBanner(video: v)
                    .padding(.leading, Self.barWidth + Self.gap)
            }
            row
        }
        .frame(width: side + Self.barWidth + Self.gap)
    }

    private var row: some View {
        HStack(spacing: Self.gap) {
            if app.hidesEvaluation {
                Color.clear.frame(width: Self.barWidth, height: side)
            } else if let v = app.video {
                // During the video the bar is always there: it follows the game's eval, and dims off the game.
                EvalBar(eval: app.barEval, flipped: app.flipped, lively: true,
                        pulse: v.swingClass.map { (v.swingEpoch, Theme.color(for: $0)) })
                    .frame(height: side)
                    .opacity(v.barDimmed ? 0.4 : 1)
                    .animation(.easeOut(duration: 0.25), value: v.barDimmed)
            } else {
                EvalBar(eval: app.barEval, flipped: app.flipped)
                    .frame(height: side)
                    .opacity(app.lessonPreview == nil ? 1 : 0.35)   // a demonstrated line isn't evaluated
                    .animation(.easeOut(duration: 0.2), value: app.lessonPreview == nil)
            }
            BoardView(side: side)
        }
        .frame(width: side + Self.barWidth + Self.gap, height: side)
        .overlay(alignment: app.boardPosition.turn == .white
                 ? (app.flipped ? .topTrailing : .bottomTrailing)
                 : (app.flipped ? .bottomTrailing : .topTrailing)) {
            TurnDot(turn: app.boardPosition.turn)
                .offset(x: 16)
        }
        .animation(.easeInOut(duration: 0.25), value: app.boardPosition.turn)
        .animation(.easeInOut(duration: 0.25), value: app.flipped)
    }
}

private struct NavigationRow: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        HStack(spacing: 6) {
            navButton("backward.end.fill", "First position (Home)", enabled: app.canGoBack) { app.first() }
            navButton("chevron.left", "Previous move (\u{2190})", enabled: app.canGoBack) { app.back() }
            navButton("chevron.right", "Next move (\u{2192})", enabled: app.canGoForward) { app.forward() }
            navButton("forward.end.fill", "Last position (End)", enabled: app.canGoForward) { app.last() }
        }
        .frame(maxWidth: 520)
        .padding(.leading, 36)
    }

    private func navButton(_ symbol: String, _ help: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 14, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 34)
        }
        .buttonStyle(QuietButtonStyle())
        .disabled(!enabled)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Small dot just outside the board's right edge, beside the side-to-move's back rank.
private struct TurnDot: View {
    let turn: Side
    var body: some View {
        let name = turn == .white ? "White" : "Black"
        Circle()
            .fill(turn == .white ? Color(red: 0.96, green: 0.96, blue: 0.94) : Color(red: 0.106, green: 0.133, blue: 0.125))
            .overlay(Circle().stroke(Theme.ink2, lineWidth: 1.2))
            .frame(width: 11, height: 11)
            .help("\(name) to move")
            .accessibilityLabel("\(name) to move")
    }
}

/// The "why" of the summary example being shown on the board, with its concept as a heading. Clears itself when
/// the user moves to another position (see `AppModel.lessonFocus`), or with the close button / Escape.
struct LessonCaption: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        Group {
            if let f = app.lessonFocus, f.nodeID == app.currentID, !app.hidesEvaluation {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Image(systemName: "lightbulb").font(.system(size: 10.5, weight: .semibold))
                            Text(f.title.uppercased()).font(.system(size: 11, weight: .semibold)).tracking(0.7)
                                .lineLimit(1)
                            Text(moveLabel(app.game, f.nodeID)).font(.mono(11, weight: .semibold)).foregroundStyle(Theme.ink3)
                        }
                        .foregroundStyle(Theme.lesson)
                        Text(f.why ?? "An example of this idea from the game.")
                            .font(.system(size: 14)).foregroundStyle(f.why == nil ? Theme.ink3 : Theme.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    Button { app.clearLessonFocus() } label: {
                        Image(systemName: "xmark").font(.system(size: 10.5, weight: .bold)).foregroundStyle(Theme.ink3)
                            .frame(width: 20, height: 20).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Hide this explanation (Esc)")
                    .accessibilityLabel("Hide explanation")
                }
                .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 8)
                .frame(minHeight: 44)
                .frame(maxWidth: 520 + 36, alignment: .leading)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.line, lineWidth: 1))
                .overlay(alignment: .leading) { Rectangle().fill(Theme.lesson).frame(width: 3).clipShape(RoundedRectangle(cornerRadius: 1.5)) }
                .transition(.opacity)
                .accessibilityElement(children: .contain)
            }
        }
        .animation(.easeOut(duration: 0.15), value: app.lessonFocus)
    }
}

// MARK: - Inspector resize handle

/// The divider between the board and the side panel: a hairline with a wider grab area. Drag to resize,
/// double-click to restore the default width.
struct InspectorResizeHandle: View {
    @Binding var width: Double
    let range: ClosedRange<Double>
    let fallback: Double
    @State private var dragStart: Double?
    @State private var hovering = false

    var body: some View {
        Rectangle().fill(Theme.line).frame(width: 1)
            .overlay {
                Color.clear.frame(width: 9).contentShape(Rectangle())
                    .onHover { inside in
                        hovering = inside
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .onTapGesture(count: 2) { width = fallback }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { v in
                            let start = dragStart ?? min(max(width, range.lowerBound), range.upperBound)
                            dragStart = start
                            width = min(max(start - v.translation.width, range.lowerBound), range.upperBound)
                        }
                        .onEnded { _ in dragStart = nil })
                    .onDisappear { if hovering { NSCursor.pop(); hovering = false } }
            }
            .accessibilityLabel("Resize side panel")
            .help("Drag to resize the side panel; double-click to reset")
    }
}
