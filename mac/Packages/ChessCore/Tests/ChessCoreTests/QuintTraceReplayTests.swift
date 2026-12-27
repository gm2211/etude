import Foundation
import XCTest
@testable import ChessCore

/// Replays the ITF traces that `./formal/specify trace export` writes from the Quint models in formal/models
/// through the production types, so the models and the Swift code cannot drift apart unnoticed.
/// Requirements: engine-analysis "Snapshots never mix search depths" and "Revisiting a position resumes its time budget".
final class QuintTraceReplayTests: XCTestCase {
    private static let repoRoot: URL = {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        return url
    }()

    private func traces(_ model: String) throws -> [[[String: Any]]] {
        let dir = Self.repoRoot.appendingPathComponent("formal/traces/\(model)")
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".itf.json") }
        XCTAssertFalse(files.isEmpty, "no traces in \(dir.path); run ./formal/specify trace export")
        return try files.map { file in
            let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
            return try XCTUnwrap(json?["states"] as? [[String: Any]], file.lastPathComponent)
        }
    }

    private func int(_ value: Any?) throws -> Int {
        if let n = value as? Int { return n }
        let big = try XCTUnwrap((value as? [String: Any])?["#bigint"] as? String)
        return try XCTUnwrap(Int(big))
    }

    private func intSet(_ value: Any?) throws -> Set<Int> {
        let items = try XCTUnwrap((value as? [String: Any])?["#set"] as? [Any])
        return Set(try items.map { try int($0) })
    }

    // MARK: SnapshotAccumulator.qnt, module Accumulator

    func testReplaysQuintTracesThroughSnapshotAccumulator() throws {
        var steps = 0
        for states in try traces("Accumulator") {
            let first = try XCTUnwrap(states.first?["acc"] as? [String: Any])
            var acc = SnapshotAccumulator(expectedPVs: try int(first["expected"]))
            for state in states.dropFirst() {
                let input = try XCTUnwrap(state["input"] as? [String: Any])
                var info = UCIInfo()
                info.multipv = try int(input["multipv"])
                info.depth = try int(input["depth"])
                info.isBound = try XCTUnwrap(input["isBound"] as? Bool)
                info.scoreCp = 10
                info.pv = ["e2e4"]
                let snapshot = acc.accumulate(info)
                let published = try XCTUnwrap(state["published"] as? Bool)
                XCTAssertEqual(snapshot != nil, published, "published differs at step \(steps)")
                if let snapshot, published {
                    XCTAssertEqual(snapshot.depth, try int(state["pubDepth"]))
                    XCTAssertEqual(Set(snapshot.pvs.map(\.multipv)), try intSet(state["pubKeys"]))
                    XCTAssertEqual(Set(snapshot.pvs.map(\.depth)), try intSet(state["pubDepths"]))
                }
                let model = try XCTUnwrap(state["acc"] as? [String: Any])
                XCTAssertEqual(acc.expectedPVs, try int(model["expected"]), "expectedPVs differs at step \(steps)")
                steps += 1
            }
        }
        XCTAssertGreaterThan(steps, 0)
    }

    // MARK: EngineBudget.qnt, module Ledger

    func testReplaysQuintTracesThroughEngineBudgetLedger() throws {
        let budget = 2  // EngineBudget.qnt Budget
        var steps = 0
        for states in try traces("Ledger") {
            var ledger = EngineBudgetLedger()
            for (previous, state) in zip(states, states.dropFirst()) {
                let before = try XCTUnwrap(previous["spent"] as? [String: Any])
                let after = try XCTUnwrap(state["spent"] as? [String: Any])
                let extBefore = try XCTUnwrap(previous["extended"] as? [String: Any])
                let extAfter = try XCTUnwrap(state["extended"] as? [String: Any])
                let spentBefore = try pairs(before), spentAfter = try pairs(after)
                let extendedBefore = try pairs(extBefore), extendedAfter = try pairs(extAfter)
                // Recover the action from the state change (think, keepThinking, reset or visit).
                if spentAfter.values.allSatisfy({ $0 == 0 }) && extendedAfter.values.allSatisfy({ $0 == 0 })
                    && (spentBefore != spentAfter || extendedBefore != extendedAfter) {
                    ledger.reset()
                } else if let key = spentAfter.keys.first(where: { spentAfter[$0] != spentBefore[$0] }) {
                    XCTAssertFalse(ledger.isExhausted(key, budget: budget), "the model thought on an exhausted key")
                    ledger.record(key, elapsed: 1)
                } else if let key = extendedAfter.keys.first(where: { extendedAfter[$0] != extendedBefore[$0] }) {
                    ledger.extend(key, budget: budget)
                }
                for key in spentAfter.keys {
                    XCTAssertEqual(ledger.spentTime(key), TimeInterval(spentAfter[key] ?? 0), "spent differs at step \(steps)")
                    let cap = max(budget, extendedAfter[key] ?? 0)
                    let modelExhausted = cap - (spentAfter[key] ?? 0) <= 0
                    XCTAssertEqual(ledger.isExhausted(key, budget: budget), modelExhausted, "exhaustion differs at step \(steps)")
                }
                steps += 1
            }
        }
        XCTAssertGreaterThan(steps, 0)
    }

    private func pairs(_ map: [String: Any]) throws -> [String: Int] {
        let entries = try XCTUnwrap(map["#map"] as? [[Any]])
        var out: [String: Int] = [:]
        for entry in entries { out[try XCTUnwrap(entry.first as? String)] = try int(entry.last) }
        return out
    }
}
