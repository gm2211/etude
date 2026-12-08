import SwiftUI

/// The Mac's Settings window as a sheet: the same three panes (Engine, AI, Voice).
struct SettingsSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @AppStorage(SettingsTab.key) private var tab = SettingsTab.engine

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Settings", selection: $tab) {
                    Label("Engine", systemImage: "cpu").tag(SettingsTab.engine)
                    Label("AI", systemImage: "sparkles").tag(SettingsTab.ai)
                    Label("Voice", systemImage: "waveform").tag(SettingsTab.voice)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal, 16).padding(.vertical, 10)
                Divider()
                switch tab {
                case SettingsTab.ai:
                    ScrollView { AIProvidersView().frame(maxWidth: .infinity) }
                case SettingsTab.voice:
                    NarrationSettingsView()
                default:
                    ScrollView {
                        EngineSettingsForm(settings: app.engine.settings)
                            .padding(20)
                            .frame(maxWidth: 560)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .background(Theme.surface)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

/// The Mac's About panel: what the app is, and the credits.
struct AboutSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    Image("AppIconiOSPreview")
                        .resizable()
                        .frame(width: 96, height: 96)
                        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                        .shadow(color: .black.opacity(0.2), radius: 6, y: 3)
                        .accessibilityHidden(true)
                    VStack(spacing: 2) {
                        Text("Étude").font(.display(30)).foregroundStyle(Theme.ink)
                        Text(versionText).font(.system(size: 13)).foregroundStyle(Theme.ink3)
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        Text("A chess game importer and analysis board.")
                        Text("Analysis engine: Stockfish 18, \u{00A9} the Stockfish developers, licensed under the GNU General Public License v3 (a copy is included in the app as Stockfish-Copying.txt). Source code: [github.com/official-stockfish/Stockfish](https://github.com/official-stockfish/Stockfish/tree/sf_18) (tag sf_18).")
                        Text("Pieces: cburnett set by Colin M.L. Burnett, CC BY-SA 3.0.")
                    }
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.ink2)
                    .tint(Theme.accent)
                    .frame(maxWidth: 460, alignment: .leading)
                }
                .padding(24)
                .frame(maxWidth: .infinity)
            }
            .background(Theme.surface)
            .navigationTitle("About")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }

    private var versionText: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "Version \(v) (\(b))"
    }
}
