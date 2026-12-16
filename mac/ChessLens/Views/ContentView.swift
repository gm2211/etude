import SwiftUI
import UniformTypeIdentifiers
import ChessCore

struct ContentView: View {
    @Environment(AppModel.self) private var app
    /// The side panel's width, kept across launches. Clamped on use: the window may have shrunk since.
    @AppStorage("inspector.width") private var inspectorStored: Double = ContentView.defaultInspector
    static var minInspector: CGFloat { 320 }
    static let defaultInspector: Double = 380

    var body: some View {
        MainSplit()
            .navigationTitle(app.title)
            .navigationSubtitle(app.subtitle)
            .toolbar { toolbar }
            .modifier(AppChrome(cardInset: app.showInspector ? inspectorShownWidth + 1 : 0))
            #if os(macOS)
            .onAppear { PasteMonitor.install(app) }
            #endif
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

}

// MARK: - Board and side panel

/// The board column and, when shown, the resizable side panel (the Mac window, and the iPad in regular width).
/// On the iPad the panel keeps one width for portrait and another for landscape, so the board gets the room.
struct MainSplit: View {
    @Environment(AppModel.self) private var app
    @AppStorage("inspector.width") private var inspectorStored: Double = ContentView.defaultInspector
    #if os(iOS)
    @AppStorage("inspector.width.portrait") private var portraitStored: Double = 340
    @AppStorage("inspector.width.landscape") private var landscapeStored: Double = 400
    #endif
    /// The board column never gets narrower than this; the panel gives way first.
    private static var minBoardColumn: CGFloat { Platform.isMac ? 460 : 340 }

    private func inspectorWidth(_ stored: Double, in total: CGFloat) -> CGFloat {
        // iPad: the board keeps at least `minBoardColumn`; the Mac window's own minimum size takes care of that there.
        let most = Platform.isMac ? max(ContentView.minInspector, total * 0.5)
            : max(ContentView.minInspector, min(total * 0.5, total - Self.minBoardColumn))
        return min(max(CGFloat(stored), ContentView.minInspector), most)
    }

    private func storedWidth(portrait: Bool) -> Binding<Double> {
        #if os(iOS)
        portrait ? $portraitStored : $landscapeStored
        #else
        $inspectorStored
        #endif
    }

    var body: some View {
        GeometryReader { geo in
            let stored = storedWidth(portrait: geo.size.width < geo.size.height)
            let w = inspectorWidth(stored.wrappedValue, in: geo.size.width)
            HStack(spacing: 0) {
                BoardColumn()
                    .frame(minWidth: Self.minBoardColumn, maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.bg)
                if app.showInspector {
                    InspectorResizeHandle(width: stored,
                                          range: Double(ContentView.minInspector)...Double(max(ContentView.minInspector, geo.size.width * 0.5)),
                                          fallback: Platform.isMac ? ContentView.defaultInspector : (geo.size.width < geo.size.height ? 340 : 400))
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
    }
}

// MARK: - Board column

struct BoardColumn: View {
    @Environment(AppModel.self) private var app
    #if os(iOS)
    @State private var controlsHeight: CGFloat = 0
    #endif

    var body: some View {
        #if os(macOS)
        VStack(spacing: 12) {
            GeometryReader { geo in
                let side = max(160, min(geo.size.height - banner, geo.size.width - BoardStage.barWidth - BoardStage.gap))
                BoardStage(side: side)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            BoardControls()
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 16)
        #else
        // The board as large as the column allows, at the top, with its controls right under it (a tall column,
        // iPad portrait, leaves the spare room at the bottom instead of stranding the navigation row there).
        GeometryReader { geo in
            let side = max(160, min(geo.size.height - controlsHeight - 12 - banner,
                                    geo.size.width - BoardStage.barWidth - BoardStage.gap))
            VStack(spacing: 12) {
                BoardStage(side: side)
                VStack(spacing: 12) { BoardControls() }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { controlsHeight = $0 }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .padding(.horizontal, 12)
        .padding(.top, 14)
        .padding(.bottom, 16)
        #endif
    }

    private var banner: CGFloat { app.video == nil ? 0 : VideoChrome.bannerHeight + 6 }
}

/// Everything under the board: move navigation, the play banner, the video's caption and player bar, the lesson bar
/// or the example's caption.
struct BoardControls: View {
    @Environment(AppModel.self) private var app
    /// What to show: everything, only the navigation row, or everything but it (a phone on its side puts the
    /// banners beside the board, above the panel).
    enum Parts { case all, navigation, extras }
    var parts: Parts = .all

    var body: some View {
        if parts != .extras, app.video == nil { NavigationRow() }
        if parts != .navigation {
            if let session = app.playSession { PlayBanner(session: session) }
            if let v = app.video, !app.hidesEvaluation {
                VideoCaptionStrip(video: v).frame(maxWidth: 680)
                VideoPlayerBar(video: v)
            }
            else if let p = app.lessonPlayer, !app.hidesEvaluation { LessonPlayerBar(player: p) } else { LessonCaption() }
        }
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

struct NavigationRow: View {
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
                Color.clear.frame(width: Platform.isMac ? 9 : 22).contentShape(Rectangle())
                    .onHover { inside in
                        hovering = inside
                        #if os(macOS)
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                        #endif
                    }
                    .onTapGesture(count: 2) { width = fallback }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { v in
                            let start = dragStart ?? min(max(width, range.lowerBound), range.upperBound)
                            dragStart = start
                            width = min(max(start - v.translation.width, range.lowerBound), range.upperBound)
                        }
                        .onEnded { _ in dragStart = nil })
                    .onDisappear {
                        #if os(macOS)
                        if hovering { NSCursor.pop() }
                        #endif
                        hovering = false
                    }
            }
            .accessibilityLabel("Resize side panel")
            .help("Drag to resize the side panel; double-click to reset")
    }
}
