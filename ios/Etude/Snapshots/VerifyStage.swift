#if DEBUG
import SwiftUI
import ChessCore

/// Debug-only checks of the live parts (engine, AI providers) on a simulator: `-verify <name>`.
/// Each prints `verify: ...` lines to the console (`xcrun simctl launch --console`) and leaves the screen in a state
/// worth a screenshot. Like snapshots, the model is headless: the saved game is neither read nor written.
///
///   review          runs a full review of the Opera Game and reports when it completes
///   play            starts a game against the engine with the engine to move and reports its reply
///   signin-<id>     Settings > AI with that provider's sign-in running (chatgpt, claude, grok): the in-app browser
///   paste-claude    Claude's paste-code sign-in (the sign-in page is closed after a few seconds to show the field)
///   groq-key        saves a bogus Groq key and reports the provider's answer
///   keychain        reports whether the secret store round-trips
///   ui              the Opera Game after 11. Bxb5+, engine off: the starting point of EtudeUITests
///   paste           runs the menu's Paste on whatever the clipboard holds and reports the result
@MainActor
struct VerifyStage {
    let name: String

    static let requested: VerifyStage? = UserDefaults.standard.string(forKey: "verify").map(VerifyStage.init)

    /// Printed, and appended to tmp/verify.log in the app's data container
    /// (`xcrun simctl get_app_container <udid> app.chesslens.Etude data`).
    private func log(_ s: String) {
        print("verify: \(s)")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("verify.log")
        let line = Data("\(Date().formatted(date: .omitted, time: .standard)) \(s)\n".utf8)
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(line); try? h.close()
        } else {
            try? line.write(to: url)
        }
    }

    func run(_ app: AppModel) async {
        let start = Date()
        func elapsed() -> String { String(format: "%.1fs", Date().timeIntervalSince(start)) }
        log("---- \(name)")
        switch name {
        case "review":
            startEngine(app)
            try? await Task.sleep(for: .seconds(1))
            app.startReview()
            log("review started, \(app.game.mainline().count - 1) plies")
            var last = -1
            for _ in 0..<600 {
                try? await Task.sleep(for: .seconds(1))
                if app.review.done != last { last = app.review.done; log("review progress \(last) (\(elapsed()))") }
                if !app.review.running {
                    log("review finished: hasResults=\(app.review.hasResults), entries=\(app.review.entries.count) in \(elapsed())")
                    return
                }
            }
            log("review TIMED OUT after \(elapsed())")
        case "play":
            let line = app.game.mainline()
            app.goto(line[min(21, line.count - 1)])
            let engineSide = app.position.turn
            app.beginPlay(PlaySetup(userSide: engineSide == .white ? .black : .white, strength: PlayStrength(elo: 1800),
                                    thinkMillis: 1000, hideEvaluation: false))
            guard let session = app.playSession else { log("play did not start"); return }
            let anchor = session.tip
            log("play started at node \(anchor), engine plays \(engineSide)")
            for _ in 0..<60 {
                try? await Task.sleep(for: .milliseconds(500))
                if let s = app.playSession, s.tip != anchor {
                    log("engine replied \(app.game.nodes[s.tip].san) in \(elapsed())")
                    return
                }
                if let f = app.playSession?.failure { log("play failed: \(f)"); return }
            }
            log("play: no engine reply after \(elapsed())")
        case "signin-chatgpt", "signin-claude", "signin-grok":
            let id: AIProviderID = name == "signin-chatgpt" ? .chatgpt : name == "signin-claude" ? .claude : .grok
            openAISettings(app, id)
            try? await Task.sleep(for: .seconds(1))
            Task {
                do { try await AIHub.shared.signIn(id); log("\(id) sign-in returned, awaitingCode=\(AIHub.shared.awaitingCode.contains(id))") }
                catch { log("\(id) sign-in ended: \(error.localizedDescription)") }
            }
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(250))
                if let page = AIHub.shared.browserPage {
                    log("\(id) sign-in page: \(page.url.host() ?? "?")\(AIHub.shared.deviceCode[id].map { ", device code \($0)" } ?? "")")
                    return
                }
            }
            log("\(id) sign-in page did not open")
        case "paste-claude":
            openAISettings(app, .claude)
            try? await Task.sleep(for: .seconds(1))
            Task {
                do { try await AIHub.shared.signIn(.claude, paste: true) }
                catch { log("claude paste sign-in failed: \(error.localizedDescription)") }
            }
            try? await Task.sleep(for: .seconds(4))
            log("claude awaitingCode=\(AIHub.shared.awaitingCode.contains(.claude)), page=\(AIHub.shared.browserPage?.url.host() ?? "none")")
            AIHub.shared.browserPage = nil
        case "groq-key":
            openAISettings(app, .groq)
            try? await Task.sleep(for: .seconds(1))
            do {
                try await AIHub.shared.signIn(.groq, apiKey: "gsk_" + String(repeating: "x", count: 48))
                log("groq accepted a bogus key (unexpected)")
            } catch {
                log("groq said: \(error.localizedDescription)")
                app.showToast(error.localizedDescription)
            }
        case "ui":
            // The start state of EtudeUITests: the Opera Game after 11. Bxb5+ (Black to move), engine off.
            let line = app.game.mainline()
            app.goto(line[min(21, line.count - 1)])
            log("ui ready at \(app.game.nodes[app.currentID].san)")
        case "paste":
            let b = UIPasteboard.general
            log("pasteboard hasStrings=\(b.hasStrings) hasImages=\(b.hasImages) hasURLs=\(b.hasURLs)")
            app.handlePasteboard()
            try? await Task.sleep(for: .seconds(1))
            log("pendingImport=\(app.pendingImport?.title ?? "none") toast=\(app.toastText ?? "none")")
        case "keychain":
            let works = (try? await LLMSidecar.shared.keychainWorks()) ?? false
            log("keychainWorks=\(works)")
            app.showToast("Keychain works: \(works)")
        default:
            log("unknown name \(name)")
        }
    }

    private func startEngine(_ app: AppModel) {
        app.engine.onSettingsApplied = { [weak app] in app?.refreshEngine() }
        app.engineEnabled = true
        app.refreshEngine()
    }

    private func openAISettings(_ app: AppModel, _ id: AIProviderID) {
        AIHub.shared.selected = id
        UserDefaults.standard.set(SettingsTab.ai, forKey: SettingsTab.key)
        app.showSettings = true
    }
}
#endif
