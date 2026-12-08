import SwiftUI
import ChessCore

/// Picks the layout for the space the app has:
/// - regular width and height (iPad, full screen or a wide split): the Mac window's board column and side panel;
/// - compact height (an iPhone on its side): board on the left, the tabbed panel on the right;
/// - otherwise (iPhone in portrait, narrow iPad split): board on top, the tabbed panel below.
struct RootView: View {
    @Environment(AppModel.self) private var app
    @Environment(IOSUI.self) private var ui
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize

    private enum Layout { case pad, phonePortrait, phoneLandscape }

    private var layout: Layout {
        if vSize == .compact { return .phoneLandscape }
        return hSize == .regular ? .pad : .phonePortrait
    }

    var body: some View {
        @Bindable var app = app
        @Bindable var ui = ui
        NavigationStack {
            Group {
                switch layout {
                case .pad: MainSplit()
                case .phonePortrait: PhonePortraitLayout()
                case .phoneLandscape: PhoneLandscapeLayout()
                }
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Theme.surface, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar { MainToolbar(wide: layout == .pad) }
        }
        .modifier(AppChrome(cardInset: layout == .pad && app.showInspector ? 381 : 0))
        .sheet(isPresented: $app.showSettings) { SettingsSheet() }
        .sheet(isPresented: $ui.showAbout) { AboutSheet() }
        // AI sign-in pages open in Safari's sheet over whatever is showing (see AIHub.browserPage).
        .onChange(of: AIHub.shared.browserPage) { _, page in SignInBrowser.show(page) }
        .modifier(SnapshotLandscape(on: SnapshotStage.padLandscape))
        .onChange(of: app.review.running) { was, now in
            // A review that just finished: show its summary once (the user can go back to Moves).
            if was, !now, app.review.hasResults, layout != .pad { ui.phoneTab = .review }
        }
        .onChange(of: app.ask.isOpen) { _, open in
            // "Ask AI About This Move" from a menu: on the phone the Ask tab is where the chat lives.
            if open, layout != .pad { ui.phoneTab = .ask }
        }
    }
}

// MARK: - iPhone layouts

/// Width the eval bar, its gap and the turn dot outside the board's right edge take beside the board.
@MainActor private var besideBoard: CGFloat { BoardStage.barWidth + BoardStage.gap + 16 }

/// Board (with eval bar) on top at full width, the controls under it, then the panel.
struct PhonePortraitLayout: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        GeometryReader { geo in
            let watching = app.video != nil && !app.hidesEvaluation
            let banner = watching ? VideoChrome.bannerHeight + 6 : 0
            // The panel keeps at least a few rows of moves; the board takes the rest of the width.
            let byWidth = geo.size.width - besideBoard - 16
            let byHeight = geo.size.height - banner - (watching ? 150 : 300)
            let side = max(200, min(byWidth, byHeight))
            VStack(spacing: 8) {
                VStack(spacing: 8) {
                    BoardStage(side: side)
                    BoardControls()
                        .simultaneousGesture(MoveSwipe.gesture(app))
                }
                .frame(width: side + BoardStage.barWidth + BoardStage.gap)
                .offset(x: -8)
                .frame(maxWidth: .infinity)
                .padding(.top, 8)
                if watching {
                    Spacer(minLength: 0)
                } else {
                    PhonePanel()
                        .clipShape(UnevenRoundedRectangle(topLeadingRadius: 10, topTrailingRadius: 10))
                        .shadow(color: .black.opacity(0.08), radius: 6, y: -1)
                        .ignoresSafeArea(edges: .bottom)
                }
            }
        }
    }
}

/// Board on the left at full height, the panel (or, while the video plays, its caption and controls) on the right.
struct PhoneLandscapeLayout: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        GeometryReader { geo in
            let watching = app.video != nil && !app.hidesEvaluation
            let banner = watching ? VideoChrome.bannerHeight + 6 : 0
            let controls: CGFloat = watching ? 0 : 44
            let side = max(180, min(geo.size.height - banner - controls - 12, geo.size.width * 0.55 - besideBoard))
            HStack(spacing: 0) {
                VStack(spacing: 8) {
                    BoardStage(side: side)
                    if !watching {
                        BoardControls(parts: .navigation)
                            .simultaneousGesture(MoveSwipe.gesture(app))
                    }
                }
                .frame(width: side + BoardStage.barWidth + BoardStage.gap)
                .padding(.leading, 8).padding(.trailing, 24)
                .padding(.top, 6)
                .frame(maxHeight: .infinity, alignment: .top)
                if watching {
                    VStack(spacing: 12) {
                        BoardControls()
                        Spacer(minLength: 0)
                    }
                    .padding(.top, 6).padding(.trailing, 12)
                } else {
                    // The play banner and lesson caption go above the panel, where there is width for them.
                    VStack(spacing: 8) {
                        BoardControls(parts: .extras)
                            .padding(.trailing, 12)
                        PhonePanel()
                            .clipShape(UnevenRoundedRectangle(topLeadingRadius: 10))
                            .ignoresSafeArea(edges: .bottom)
                    }
                    .padding(.top, 6)
                }
            }
        }
    }
}

/// Swiping sideways steps through the moves (left: next, right: previous), on the move panel and the controls.
enum MoveSwipe {
    @MainActor static func gesture(_ app: AppModel) -> some Gesture {
        DragGesture(minimumDistance: 24)
            .onEnded { v in
                let dx = v.translation.width, dy = v.translation.height
                guard abs(dx) > 50, abs(dx) > abs(dy) * 1.6 else { return }
                if let video = app.video { dx < 0 ? video.next() : video.previous(); return }
                if let lesson = app.lessonPlayer { dx < 0 ? lesson.next() : lesson.previous(); return }
                if dx < 0 { app.forward() } else { app.back() }
            }
    }
}

/// Screenshots only (`-snapshotOrientation landscape` on an iPad, which an app cannot turn itself): the window's
/// content laid out at the landscape size and turned a quarter clockwise, so the screenshot rotated back
/// (`sips -r 270`) shows the landscape layout. Sheets are presented outside it and stay upright.
private struct SnapshotLandscape: ViewModifier {
    let on: Bool

    func body(content: Content) -> some View {
        if on {
            GeometryReader { geo in
                content
                    .frame(width: geo.size.height, height: geo.size.width)
                    .rotationEffect(.degrees(90))
                    .frame(width: geo.size.width, height: geo.size.height)
            }
            .ignoresSafeArea()
            .statusBarHidden(true)
        } else {
            content
        }
    }
}
