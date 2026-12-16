// Smoke test of in-process Stockfish inside the iOS Simulator. Not part of the app target.
// Run via ios/scripts/sim-smoke.sh, which compiles this with StockfishKit, the app's UCIEngine.swift and ChessCore
// for the simulator and starts it with `xcrun simctl spawn`. The nets must sit in a `Networks` folder next to the
// binary (where UCIEngine looks for them: Bundle.main.resourceURL/Networks).
import ChessCore
import Foundation
import StockfishKit

func say(_ s: String) { print(s); fflush(stdout) }
var failures = 0
@MainActor func fail(_ s: String) { say("FAIL \(s)"); failures += 1 }

let netsDir = Bundle.main.resourceURL!.appendingPathComponent("Networks")
let bigNet = netsDir.appendingPathComponent("nn-c288c895ea92.nnue").path
let smallNet = netsDir.appendingPathComponent("nn-37f18f62d772.nnue").path

func footprintMB() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Int(info.phys_footprint >> 20) : -1
}

struct Result { var best: String?; var depth = 0; var nodes = 0; var nps = 0; var score = ""; var lines: [String] = [] }

/// One raw engine: handshake, nets, search, and the last info line's numbers.
func rawSearch(fen: String, depth: Int, threads: Int) async -> Result {
    let engine = InProcessStockfish()
    defer { engine.terminateAndWait() }
    guard let stream = try? engine.start() else { return Result() }
    for c in ["uci", "setoption name EvalFile value \(bigNet)", "setoption name EvalFileSmall value \(smallNet)",
              "setoption name Threads value \(threads)", "setoption name Hash value 64", "isready",
              "position fen \(fen)", "go depth \(depth)"] { engine.send(c) }
    var r = Result()
    for await line in stream {
        r.lines.append(line)
        if line.hasPrefix("info depth"), line.contains(" nps ") {
            let f = line.split(separator: " ").map(String.init)
            func v(_ k: String) -> Int { f.firstIndex(of: k).flatMap { Int(f[$0 + 1]) } ?? 0 }
            r.depth = v("depth"); r.nodes = v("nodes"); r.nps = v("nps")
            if let i = f.firstIndex(of: "score") { r.score = f[i + 1] + " " + f[i + 2] }
        } else if line.hasPrefix("bestmove") {
            r.best = line.split(separator: " ").dropFirst().first.map(String.init)
            break
        }
    }
    return r
}

@MainActor func check(_ label: String, fen: String, _ r: Result) {
    let pos = try! Position(fen: fen)
    guard let best = r.best, pos.move(fromUCI: best) != nil else { return fail("\(label): bestmove \(r.best ?? "none")") }
    for l in r.lines where l.hasPrefix("info depth") && l.contains(" pv ") {
        let first = String(l.components(separatedBy: " pv ")[1].split(separator: " ")[0])
        if pos.move(fromUCI: first) == nil { return fail("\(label): foreign line \(l)") }
    }
}

let fens = [
    Position.startFEN,
    "r1bqkb1r/pppp1ppp/2n2n2/4p3/2B1P3/5N2/PPPP1PPP/RNBQK2R b KQkq - 5 4",
    "8/5pk1/6p1/8/3R4/6P1/5PKP/1r6 w - - 0 1",
]

@MainActor
func run() async {
    let info = ProcessInfo.processInfo
    say("\(info.operatingSystemVersionString), \(info.activeProcessorCount) cores, perf cores \(UCIEngine.performanceCoreCount)")
    say("footprint at start: \(footprintMB()) MB")

    // 1. One engine, depth 14 from the start position.
    let t0 = Date()
    let single = await rawSearch(fen: fens[0], depth: 14, threads: 4)
    check("single", fen: fens[0], single)
    say(String(format: "single: bestmove %@ depth %d score %@ nodes %d nps %d (%.2f s)", single.best ?? "none",
               single.depth, single.score, single.nodes, single.nps, Date().timeIntervalSince(t0)))
    if let nnue = single.lines.first(where: { $0.contains("NNUE evaluation using") }) { say("  \(nnue)") }
    if let rep = single.lines.first(where: { $0.contains("Network replica") }) { say("  \(rep)") }

    // 2. Three engines searching different positions at once.
    let t1 = Date()
    async let a = rawSearch(fen: fens[0], depth: 14, threads: 2)
    async let b = rawSearch(fen: fens[1], depth: 14, threads: 2)
    async let c = rawSearch(fen: fens[2], depth: 14, threads: 2)
    let three = await [a, b, c]
    for (i, r) in three.enumerated() {
        check("concurrent \(i)", fen: fens[i], r)
        say("concurrent \(i): bestmove \(r.best ?? "none") depth \(r.depth) score \(r.score) nps \(r.nps)")
    }
    say(String(format: "three concurrent engines: %.2f s", Date().timeIntervalSince(t1)))

    // 3. The app's actor, three at once the way the app runs them: live analysis, play opponent, AI tool.
    guard let url = UCIEngine.defaultExecutableURL else { return fail("defaultExecutableURL is nil") }
    let analysis = UCIEngine(executableURL: url)
    let play = UCIEngine(executableURL: url, threads: 2, hash: 64)
    let tool = UCIEngine(executableURL: url, threads: 2, hash: 64)
    do {
        try await analysis.start(); try await play.start(); try await tool.start()
    } catch { return fail("UCIEngine start: \(error)") }
    say("footprint with three UCIEngines started: \(footprintMB()) MB")
    func best(_ e: UCIEngine, _ fen: String, _ limit: SearchLimit) async -> (String?, Int) {
        let s: AsyncStream<EngineEvent>
        do { s = try await e.search(fen: fen, limit: limit, multiPV: 1) } catch { say("search failed: \(error)"); return (nil, 0) }
        var move: String?, depth = 0
        for await ev in s {
            switch ev {
            case .info(let i): depth = max(depth, i.depth)
            case .finished(let m, _): move = m
            }
        }
        return (move, depth)
    }
    let t2 = Date()
    async let x = best(analysis, fens[1], .infinite(depthCap: 16))
    async let y = best(play, fens[0], .moveTime(500))
    async let z = best(tool, fens[2], .depthTime(depth: 14, ms: 3000))
    let actors = await [x, y, z]
    for (i, (move, depth)) in actors.enumerated() {
        let fen = [fens[1], fens[0], fens[2]][i]
        if move.flatMap({ try! Position(fen: fen).move(fromUCI: $0) }) == nil { fail("UCIEngine \(i): \(move ?? "none")") }
        say("UCIEngine \(["analysis", "play", "tool"][i]): bestmove \(move ?? "none") depth \(depth)")
    }
    say(String(format: "three UCIEngines: %.2f s, footprint %d MB", Date().timeIntervalSince(t2), footprintMB()))
    // Settings over the caps (more threads than cores, 4 GB hash) are clamped when sent.
    await tool.setOptions(threads: 64, hash: 4096)
    let (clamped, _) = await best(tool, fens[1], .depth(10))
    if clamped == nil { fail("search with clamped options") } else { say("tool after 64 threads / 4096 MB asked: bestmove \(clamped!)") }
    // Restart, and a search on the relaunched engine.
    await play.restart()
    let (after, _) = await best(play, fens[0], .depth(8))
    if after == nil { fail("search after restart") } else { say("after restart: bestmove \(after!)") }
    await analysis.shutdown(); await play.shutdown(); await tool.shutdown()
    try? await Task.sleep(for: .milliseconds(500))
    say("footprint after shutdown: \(footprintMB()) MB")
    say(failures == 0 ? "PASS simulator smoke" : "FAIL simulator smoke: \(failures) failures")
}

await run()
exit(failures == 0 ? 0 : 1)
