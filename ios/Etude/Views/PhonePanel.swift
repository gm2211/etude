import SwiftUI
import ChessCore

/// The iPhone's panel under (or beside) the board: what the Mac's side panel stacks, as tabs.
/// Moves: the review controls and the annotated move list. Review: the winning-chances graph and the review summary
/// (video lesson, lesson, accuracy). Engine: every engine line and the on/off switch. Ask: the AI chat.
struct PhonePanel: View {
    @Environment(AppModel.self) private var app
    @Environment(IOSUI.self) private var ui

    var body: some View {
        @Bindable var ui = ui
        VStack(spacing: 0) {
            Picker("Panel", selection: $ui.phoneTab) {
                ForEach(IOSUI.PhoneTab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            switch ui.phoneTab {
            case .moves:
                VStack(spacing: 0) {
                    PanelHeader()
                    Divider()
                    MoveListView(showsSummary: false)
                }
                .simultaneousGesture(MoveSwipe.gesture(app))
            case .review:
                ReviewPane()
            case .engine:
                EnginePane()
                    .simultaneousGesture(MoveSwipe.gesture(app))
            case .ask:
                AskDrawer(available: 0, fills: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Theme.surface)
        .phaseTipHost()
    }
}

/// The Engine tab: the switch, then every line (tap a move to play the line up to it).
private struct EnginePane: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var app = app
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "cpu").font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.ink2)
                Text("Stockfish 18").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.ink)
                Spacer(minLength: 8)
                Toggle("Engine", isOn: $app.engineEnabled)
                    .labelsHidden()
                    .tint(Theme.accent)
                    .disabled(!app.engine.isAvailable)
                    .accessibilityLabel("Engine")
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            Divider()
            if app.hidesEvaluation {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Evaluation hidden").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.ink)
                    Text("It comes back when the game ends or you stop playing.")
                        .font(.system(size: 13)).foregroundStyle(Theme.ink3)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    EngineStrip(alwaysExpanded: true)
                }
            }
        }
    }
}

/// The Review tab: the review controls, then the graph and the whole summary in one scroll.
private struct ReviewPane: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(spacing: 0) {
            PanelHeader()
            Divider()
            if app.hidesEvaluation {
                note("Review hidden", "It comes back when the game ends or you stop playing.")
            } else if app.review.hasResults {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        PinnedEvalGraph()
                        ReviewSummarySection()
                    }
                }
            } else if !app.review.running {
                note("No review yet",
                     "Review the game to chart both sides' winning chances, find the critical moments and get a video lesson of the game.")
            } else {
                Spacer(minLength: 0)
            }
        }
    }

    private func note(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.ink)
            Text(text).font(.system(size: 13)).foregroundStyle(Theme.ink3).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(14)
    }
}
