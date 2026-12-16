import SwiftUI
import ChessCore

/// The Mac app's menu commands with the same keyboard shortcuts, for an iPad with a hardware keyboard (hold ⌘ to see
/// them). Arrow keys, F, Space and Esc are handled by `AppChrome`.
struct EtudeCommands: Commands {
    let model: AppModel
    let ui: IOSUI

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About Étude") { ui.showAbout = true }
        }
        CommandGroup(replacing: .appSettings) {
            Button("Settings\u{2026}") { model.showSettings = true }.keyboardShortcut(",")
        }
        CommandGroup(replacing: .newItem) {
            Button("New Game") { model.newGame() }.keyboardShortcut("n")
            Button("Open PGN\u{2026}") { model.showFileImporter = true }.keyboardShortcut("o")
            Button("Import\u{2026}") { model.openImporter() }.keyboardShortcut("i", modifiers: [.command, .shift])
            Button("Set Up Position\u{2026}") { model.openSetup() }.keyboardShortcut("e", modifiers: [.command, .shift])
        }
        CommandGroup(after: .pasteboard) {
            Button("Paste Game or Position") { model.handlePasteboard() }.keyboardShortcut("v", modifiers: [.command, .shift])
            Button("Copy FEN") { model.copyFEN() }.keyboardShortcut("c", modifiers: [.command, .shift])
            Button("Copy PGN") { model.copyPGN() }.keyboardShortcut("c", modifiers: [.command, .option])
            Button("Clear Explored Lines") { model.requestClearExploredLines() }
                .keyboardShortcut(.delete, modifiers: [.command, .shift])
                .disabled(model.exploredCount == 0)
            Button("Clear All Side Lines") { model.requestClearSideLines() }
                .keyboardShortcut(.delete, modifiers: [.command, .option, .shift])
                .disabled(model.sideLineCount == 0)
        }
        CommandMenu("Board") {
            Button(model.playSession == nil ? "Continue Against Engine\u{2026}" : "Stop Playing Against Engine") { model.togglePlay() }
                .keyboardShortcut("p", modifiers: [.command, .option])
            Button("Ask AI About This Position\u{2026}") { model.toggleAsk() }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .disabled(!model.canAskAI && !model.ask.isOpen)
            Divider()
            Button("Flip Board") { model.toggleFlip() }.keyboardShortcut("f", modifiers: [.command, .shift])
            Divider()
            Button("Previous Move") { model.back() }.keyboardShortcut("[")
            Button("Next Move") { model.forward() }.keyboardShortcut("]")
            Button("First Position") { model.first() }.keyboardShortcut("[", modifiers: [.command, .shift])
            Button("Last Position") { model.last() }.keyboardShortcut("]", modifiers: [.command, .shift])
        }
        CommandMenu("Analysis") {
            Button(model.engineEnabled ? "Turn Engine Off" : "Turn Engine On") { model.engineEnabled.toggle() }
                .keyboardShortcut("e")
            Button("Review Game") { model.showInspector = true; model.startReview() }
                .keyboardShortcut("r")
            Button(model.showInspector ? "Hide Side Panel" : "Show Side Panel") { model.showInspector.toggle() }
                .keyboardShortcut("0", modifiers: [.command, .option])
        }
    }
}
