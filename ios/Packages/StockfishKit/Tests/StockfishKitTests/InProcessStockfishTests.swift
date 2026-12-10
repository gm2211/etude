import ChessCore
import Foundation
import StockfishKit
import XCTest

/// Collects an engine's output lines on a background task so tests can wait for one with a timeout.
final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    private var cursor = 0
    private var ended = false

    init(_ stream: AsyncStream<String>) {
        Task.detached { [self] in
            for await line in stream { lock.withLock { lines.append(line) } }
            lock.withLock { ended = true }
        }
    }

    var all: [String] { lock.withLock { lines } }
    var finished: Bool { lock.withLock { ended } }

    /// The next line (after the previous match) satisfying `match`, or nil after `timeout` seconds.
    func next(timeout: TimeInterval = 30, where match: (String) -> Bool) async -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let found: String? = lock.withLock {
                while cursor < lines.count {
                    let line = lines[cursor]
                    cursor += 1
                    if match(line) { return line }
                }
                return nil
            }
            if let found { return found }
            if finished { return nil }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return nil
    }

    func waitUntilFinished(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if finished { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return finished
    }
}

final class InProcessStockfishTests: XCTestCase {
    static let netsDir: URL = {
        if let env = ProcessInfo.processInfo.environment["STOCKFISH_NETS"] { return URL(fileURLWithPath: env) }
        // Tests/StockfishKitTests/<file> -> ios/vendor/nets
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent("vendor/nets")
    }()

    static let bigNet = netsDir.appendingPathComponent("nn-c288c895ea92.nnue")
    static let smallNet = netsDir.appendingPathComponent("nn-37f18f62d772.nnue")

    func requireNets() throws {
        guard FileManager.default.fileExists(atPath: Self.bigNet.path),
              FileManager.default.fileExists(atPath: Self.smallNet.path) else {
            throw XCTSkip("NNUE nets missing at \(Self.netsDir.path); run ios/scripts/build-stockfish-ios.sh")
        }
    }

    /// Starts an engine, does the UCI handshake, loads the nets and waits for readyok.
    func readyEngine(threads: Int = 1, hash: Int = 16, file: StaticString = #filePath, line: UInt = #line) async throws
        -> (InProcessStockfish, Lines) {
        let engine = InProcessStockfish()
        let lines = Lines(try engine.start())
        engine.send("uci")
        let ok = await lines.next { $0 == "uciok" }
        XCTAssertNotNil(ok, "no uciok", file: file, line: line)
        engine.send("setoption name EvalFile value \(Self.bigNet.path)")
        engine.send("setoption name EvalFileSmall value \(Self.smallNet.path)")
        engine.send("setoption name Threads value \(threads)")
        engine.send("setoption name Hash value \(hash)")
        engine.send("isready")
        let ready = await lines.next { $0 == "readyok" }
        XCTAssertNotNil(ready, "no readyok", file: file, line: line)
        return (engine, lines)
    }

    func testHandshake() async throws {
        let engine = InProcessStockfish()
        let lines = Lines(try engine.start())
        engine.send("uci")
        let ok = await lines.next { $0 == "uciok" }
        XCTAssertEqual(ok, "uciok")
        XCTAssertTrue(lines.all.contains { $0.hasPrefix("id name Stockfish 18") }, lines.all.joined(separator: "\n"))
        XCTAssertTrue(lines.all.contains { $0.hasPrefix("option name EvalFile ") })
        engine.send("isready")
        let ready = await lines.next { $0 == "readyok" }
        XCTAssertEqual(ready, "readyok")
        engine.terminateAndWait()
        XCTAssertFalse(engine.isRunning)
    }

    func testDepthSearchFromStart() async throws {
        try requireNets()
        let (engine, lines) = try await readyEngine()
        defer { engine.terminateAndWait() }
        engine.send("position startpos")
        engine.send("go depth 12")
        let best = await lines.next { $0.hasPrefix("bestmove ") }
        let move = try XCTUnwrap(best?.split(separator: " ").dropFirst().first.map(String.init))
        XCTAssertNotNil(Position.start.move(fromUCI: move), "illegal bestmove \(move)")
        let infos = lines.all.filter { $0.hasPrefix("info depth") }
        XCTAssertTrue(infos.contains { $0.contains(" depth 12 ") && $0.contains(" score cp ") }, infos.joined(separator: "\n"))
        XCTAssertTrue(lines.all.contains { $0.contains("NNUE evaluation using") && $0.contains("nn-c288c895ea92") })
    }

    func testThreeEnginesSearchConcurrently() async throws {
        try requireNets()
        let fens = [
            Position.startFEN,
            "r1bqkb1r/pppp1ppp/2n2n2/4p3/2B1P3/5N2/PPPP1PPP/RNBQK2R b KQkq - 5 4",   // black to move
            "8/5pk1/6p1/8/3R4/6P1/5PKP/1r6 w - - 0 1",                                // rook endgame
        ]
        var engines: [(InProcessStockfish, Lines)] = []
        for _ in fens { engines.append(try await readyEngine(threads: 2)) }
        defer { for (e, _) in engines { e.terminateAndWait() } }
        for (i, (engine, _)) in engines.enumerated() {
            engine.send("position fen \(fens[i])")
            engine.send("go depth 16")
        }
        for (i, (_, lines)) in engines.enumerated() {
            let position = try Position(fen: fens[i])
            let best = await lines.next(timeout: 60) { $0.hasPrefix("bestmove ") }
            let move = try XCTUnwrap(best?.split(separator: " ").dropFirst().first.map(String.init), "engine \(i)")
            XCTAssertNotNil(position.move(fromUCI: move), "engine \(i): bestmove \(move) is not legal in its own position")
            // Every PV this engine printed starts with a move legal in its own position: no lines from the others.
            let pvs = lines.all.filter { $0.hasPrefix("info depth") && $0.contains(" pv ") }
            XCTAssertFalse(pvs.isEmpty)
            for pv in pvs {
                let first = String(pv.components(separatedBy: " pv ")[1].split(separator: " ")[0])
                XCTAssertNotNil(position.move(fromUCI: first), "engine \(i) printed a foreign line: \(pv)")
            }
            XCTAssertEqual(lines.all.filter { $0.hasPrefix("bestmove") }.count, 1, "engine \(i)")
        }
    }

    func testStopDuringInfiniteReturnsPromptly() async throws {
        try requireNets()
        let (engine, lines) = try await readyEngine(threads: 2)
        defer { engine.terminateAndWait() }
        engine.send("position startpos moves e2e4 e7e5")
        engine.send("go infinite")
        let info = await lines.next { $0.hasPrefix("info depth") }
        XCTAssertNotNil(info)
        try await Task.sleep(for: .milliseconds(300))
        let stopped = Date()
        engine.send("stop")
        let best = await lines.next(timeout: 2) { $0.hasPrefix("bestmove ") }
        XCTAssertNotNil(best)
        XCTAssertLessThan(Date().timeIntervalSince(stopped), 0.5)
    }

    func testCreateDestroyTwentyTimes() async throws {
        try requireNets()
        var footprints: [UInt64] = []
        for i in 0..<20 {
            let (engine, lines) = try await readyEngine(threads: 2)
            if i % 2 == 0 {
                engine.send("position startpos")
                engine.send("go depth 6")
                _ = await lines.next { $0.hasPrefix("bestmove ") }
            }
            engine.terminateAndWait()
            let finished = await lines.waitUntilFinished(timeout: 1)
            XCTAssertTrue(finished, "stream did not finish (\(i))")
            footprints.append(Self.footprint())
        }
        // Each engine holds ~110 MB of nets; a leak would show up as steady growth.
        let growthMB = Double(Int64(footprints.last!) - Int64(footprints[1])) / 1_048_576
        XCTAssertLessThan(growthMB, 40, "footprint grew by \(growthMB) MB: \(footprints.map { $0 >> 20 })")
    }

    func testDestroyWhileSearching() async throws {
        try requireNets()
        let (engine, lines) = try await readyEngine(threads: 4, hash: 64)
        engine.send("position startpos")
        engine.send("go infinite")
        _ = await lines.next { $0.hasPrefix("info depth") }
        let t0 = Date()
        engine.terminateAndWait()
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1)
        XCTAssertFalse(engine.isRunning)
        let finished = await lines.waitUntilFinished(timeout: 1)
        XCTAssertTrue(finished)

        // The non-blocking terminate also ends a running search, and onExit fires.
        let other = InProcessStockfish()
        let exited = expectation(description: "onExit")
        let otherLines = Lines(try other.start(onExit: { exited.fulfill() }))
        other.send("setoption name EvalFile value \(Self.bigNet.path)")
        other.send("setoption name EvalFileSmall value \(Self.smallNet.path)")
        other.send("go infinite")
        _ = await otherLines.next { $0.hasPrefix("info depth") }
        other.terminate()
        await fulfillment(of: [exited], timeout: 2)
    }

    func testMissingNetEndsOnlyThatEngine() async throws {
        let engine = InProcessStockfish()
        let exited = expectation(description: "onExit")
        let lines = Lines(try engine.start(onExit: { exited.fulfill() }))
        engine.send("setoption name EvalFile value /nonexistent/nn-c288c895ea92.nnue")
        engine.send("go depth 1")
        await fulfillment(of: [exited], timeout: 5)
        let finished = await lines.waitUntilFinished(timeout: 1)
        XCTAssertTrue(finished)
        XCTAssertFalse(engine.isRunning)
        XCTAssertTrue(lines.all.contains { $0.contains("was not loaded successfully") }, lines.all.joined(separator: "\n"))
        engine.send("isready")   // ignored, no crash
        engine.terminateAndWait()
    }

    static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? info.phys_footprint : 0
    }
}
