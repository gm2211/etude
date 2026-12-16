#if !canImport(KokoroTTS)
import Foundation
import VoiceKit

// The Kokoro voice needs sherpa-onnx, which is linked only into the Mac app. Without it these stand-ins keep the shared
// narration code compiling: Kokoro is never installed, so the system voice is always used.
// To offer Kokoro on iOS: build sherpa-onnx for iOS, add the KokoroTTS package to ios/project.yml; this file then
// compiles to nothing and mac/ChessLens/Narration/KokoroNarrator.swift takes over.

enum KokoroVoice: String, CaseIterable, Sendable, Codable {
    case heart = "af_heart"
    case bella = "af_bella"
    case emma = "bf_emma"
    case michael = "am_michael"

    static let `default` = KokoroVoice.heart

    var displayName: String {
        switch self {
        case .heart: "Heart (US)"
        case .bella: "Bella (US)"
        case .emma: "Emma (UK)"
        case .michael: "Michael (US)"
        }
    }
}

@MainActor
enum KokoroRuntime {
    static let store = KokoroStore.standard
    static var directory: URL? { nil }
    static var isAvailable: Bool { false }
    static func refresh() {}
}

@MainActor
final class KokoroNarrator {
    enum Outcome { case finished, stopped, unavailable }
    var isSpeaking: Bool { false }
    func prepare(_ texts: [String], voice: KokoroVoice) {}
    func speak(_ text: String, voice: KokoroVoice) async -> Outcome { .unavailable }
    func stop() {}
}

extension KokoroNarrator: Narrator {
    func speak(_ text: String) async {}
}
#endif
