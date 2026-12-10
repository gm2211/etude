import SwiftUI
import UniformTypeIdentifiers
import ChessCore

/// What every layout of the main window shares, whatever goes where: the import and play sheets, the confirmation
/// alerts, file import, drag and drop with its confirmation card, the toast, and the keyboard (arrows, F, Space, Esc).
/// The Mac window (`ContentView`) and the iPhone and iPad layouts put their board and panel inside it.
struct AppChrome: ViewModifier {
    @Environment(AppModel.self) private var app
    @FocusState private var focused: Bool
    /// Room on the trailing side the confirmation card keeps clear, so it centres on the board (the side panel's width).
    var cardInset: CGFloat = 0

    func body(content: Content) -> some View {
        @Bindable var app = app
        content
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
            .sheet(isPresented: $app.showPlaySetup, onDismiss: { focused = true }) { PlaySetupSheet() }
            .fileImporter(isPresented: $app.showFileImporter, allowedContentTypes: ImportSheet.pgnTypes) { result in
                if case .success(let url) = result { app.handleFileURL(url) }
            }
            .onDrop(of: [.fileURL, .image, .url, .plainText], isTargeted: $app.isDropTargeted) { providers in
                DropLoader.load(providers) { app.handleDropped($0) }
            }
            .overlay { if app.isDropTargeted { dropOverlay } }
            .overlay { if app.pendingImport != nil { ImportConfirmCard(inspectorWidth: cardInset) } }
            .overlay(alignment: .bottom) { toast }
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .onKeyPress(phases: [.down, .repeat]) { press in handleKey(press) }
            .onAppear { focused = true }
            .onChange(of: app.showImport) { _, shown in if !shown { focused = true } }
            .onChange(of: app.ask.isOpen) { _, open in if !open { focused = true } }       // arrow keys work again
    }

    // MARK: Pieces

    private var toast: some View {
        Group {
            if let t = app.toastText {
                Text(t)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(Theme.bg)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16).padding(.vertical, 9)
                    .background(Theme.ink, in: RoundedRectangle(cornerRadius: 6))
                    .shadow(color: .black.opacity(0.2), radius: 8, y: 3)
                    .padding(.horizontal, 16)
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
}
