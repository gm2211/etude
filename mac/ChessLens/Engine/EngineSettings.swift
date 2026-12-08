import Foundation
import Observation
import ChessCore

@Observable @MainActor
final class EngineSettings {
    #if os(macOS)
    static let hashSizes = [64, 128, 256, 512, 1024, 2048]
    static var threadRange: ClosedRange<Int> { 1...max(1, ProcessInfo.processInfo.activeProcessorCount) }
    static let defaultHash = EngineConfig.defaultHash
    #else
    // iOS: the analysis, play and AI-tool engines share the app's memory and the phone's cores.
    static let hashSizes = [16, 32, 64, 128, 256]
    static var threadRange: ClosedRange<Int> { 1...max(1, min(UCIEngine.performanceCoreCount, 4)) }
    static let defaultHash = 64
    #endif
    static let lineRange = 1...5
    private static let key = "engineSettings"
    private static let threadsMigratedKey = "engineThreadsDefaultMigrated"

    private(set) var config: EngineConfig
    /// Called with (old, new) after a change was stored.
    @ObservationIgnored var onChange: ((EngineConfig, EngineConfig) -> Void)?

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode(EngineConfig.self, from: data) {
            var saved = saved
            // One-time: users who never changed threads (still the old "all performance cores") get the cooler default.
            if !UserDefaults.standard.bool(forKey: Self.threadsMigratedKey) {
                saved.threads = EngineConfig.migratedThreads(saved: saved.threads, performanceCores: UCIEngine.performanceCoreCount)
            }
            config = Self.clamped(saved)
        } else {
            config = Self.clamped(EngineConfig(threads: EngineConfig.defaultThreads(performanceCores: UCIEngine.performanceCoreCount),
                                               hash: Self.defaultHash))
        }
        UserDefaults.standard.set(true, forKey: Self.threadsMigratedKey)
    }

    private static func clamped(_ c: EngineConfig) -> EngineConfig {
        var c = c
        c.lines = min(max(c.lines, lineRange.lowerBound), lineRange.upperBound)
        c.threads = min(max(c.threads, threadRange.lowerBound), threadRange.upperBound)
        c.hash = hashSizes.min { abs($0 - c.hash) < abs($1 - c.hash) } ?? defaultHash
        return c
    }

    func edit(_ change: (inout EngineConfig) -> Void) {
        var c = config
        change(&c)
        commit(c)
    }

    private func commit(_ new: EngineConfig) {
        let new = Self.clamped(new)
        guard new != config else { return }
        let old = config
        config = new
        if let data = try? JSONEncoder().encode(new) { UserDefaults.standard.set(data, forKey: Self.key) }
        onChange?(old, new)
    }
}
