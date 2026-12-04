import CoreGraphics
import Foundation
import ImageIO
import XCTest

@testable import BoardVision

/// Evaluation on real browser screenshots (provenance: THIRD_PARTY.md).
///
/// Every image `<name>.jpg` has a sidecar `<name>.json` with `fen` (FEN piece-placement field, rank 8 first, White's
/// point of view), `bottom` ("white" or "black": the colour drawn at the bottom of the screen) and descriptive fields
/// (`site`, `pieceSet`, `boardTheme`, `viewport`).
///
/// Groups: `lichess-open` = `Fixtures/RealBoards` (committed, openly licensed piece sets, asserted);
/// `lichess-unseen` and `chesscom` = `Fixtures/RealBoardsLocal` (never committed, reported only; the folder is
/// optional and the test skips it when absent).
final class RealBoardsTests: XCTestCase {
    /// Measured on 2026-12-04 with the shipped `PieceNet.bin`, group `lichess-open` (9 committed boards): 9 located,
    /// 0 orientation errors, 8 exact boards, 3 wrong squares (chessnut: d8 q read as Q, c4 and c1 B read as N), the
    /// same 3 before and after the position validator. For reference, the local groups measured the same day:
    /// lichess-unseen 7 located, 61 wrong squares (42 of them one `companion` board, 17 one `gioco` board);
    /// chesscom 5 located, 0 wrong. The test fails when the shipped model or the pipeline gets worse on lichess-open;
    /// when a better model ships, lower these numbers.
    static let baselineLocated = 9
    static let baselineOrientationWrong = 0
    static let baselineFinalWrong = 3  // wrong squares after the position validator, over located boards
    static let baselineRawWrong = 3  // wrong squares of the raw classifier (no validator), over located boards

    // MARK: model

    private static let pieceChars = Array(".PNBRQKpnbrqk")  // index = class id, see PieceNet.classLabels

    private struct Case {
        var name: String
        var group: String
        var url: URL
        var fen: String
        var whiteAtBottom: Bool
    }

    private struct Outcome {
        var located = false
        var recognized = false
        var orientationOK = false
        var exact = false
        var finalWrong: [(square: String, expected: Character, got: Character)] = []
        var rawWrong: [(square: String, expected: Character, got: Character)] = []
    }

    private struct Totals {
        var boards = 0, located = 0, orientationOK = 0, exact = 0, finalWrong = 0, rawWrong = 0
        var finalConf: [String: Int] = [:]
        var rawConf: [String: Int] = [:]
    }

    private static func expand(_ placement: String) -> [Character] {
        var out: [Character] = []
        for ch in placement {
            if let n = ch.wholeNumberValue { out += [Character](repeating: ".", count: n) } else if ch != "/" { out.append(ch) }
        }
        return out
    }

    private static func square(whiteIndex i: Int) -> String {  // i: 0 = a8 ... 63 = h1 (rank 8 first)
        "\(Character(UnicodeScalar(UInt8(97 + i % 8))))\(8 - i / 8)"
    }

    // MARK: loading

    private static func cases(in dir: URL, group: (String) -> String) throws -> [Case] {
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".jpg") }.sorted()
        return try names.map { file in
            let base = String(file.dropLast(4))
            let data = try Data(contentsOf: dir.appendingPathComponent(base + ".json"))
            let meta = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
            return Case(name: base, group: group(meta["site"] ?? ""), url: dir.appendingPathComponent(file),
                        fen: try XCTUnwrap(meta["fen"]), whiteAtBottom: try XCTUnwrap(meta["bottom"]) == "white")
        }
    }

    private func loadAllCases() throws -> [Case] {
        let committed = try XCTUnwrap(Bundle.module.url(forResource: "RealBoards", withExtension: nil, subdirectory: "Fixtures"))
        var all = try Self.cases(in: committed) { _ in "lichess-open" }
        // Not a bundle resource: the folder is gitignored and may be absent, so it is found relative to this file.
        let local = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/RealBoardsLocal")
        if FileManager.default.fileExists(atPath: local.path) {
            all += try Self.cases(in: local) { $0 == "chesscom" ? "chesscom" : "lichess-unseen" }
        } else {
            print("REAL: Fixtures/RealBoardsLocal not present, skipping the local groups")
        }
        return all
    }

    // MARK: test

    /// Runs the whole pipeline on every real screenshot. The committed group is a regression guard against the numbers
    /// measured today; the local groups are only reported.
    ///
    /// Set `ETUDE_DUMP_REAL_CROPS=<dir>` to also write the crops the network sees (for `score_real` in
    /// `mac/Tools/TrainBoardModel/modal/train_sweep.py`): per group `<group>.u8` (uint8 NHWC 64x64x3) and `<group>.lbl`
    /// (one uint8 class id per crop, class order of the dataset's `meta.json`), plus `meta.json`.
    func testRealBoards() async throws {
        let cases = try loadAllCases()
        let net = try XCTUnwrap(PieceNet.loadBundled())
        let dumpDir = ProcessInfo.processInfo.environment["ETUDE_DUMP_REAL_CROPS"]
        var dumpCrops: [String: [UInt8]] = [:], dumpLabels: [String: [UInt8]] = [:]
        var dumpImages: [String: [String]] = [:], dumpMissed: [String: [String]] = [:]
        var totals: [String: Totals] = [:]

        for c in cases {
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(c.url as CFURL, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            let expected = Self.expand(c.fen)  // White POV, rank 8 first
            XCTAssertEqual(expected.count, 64, c.name)
            var t = totals[c.group] ?? Totals()
            t.boards += 1
            var o = Outcome()

            // Locator + raw classifier, exactly as the pipeline feeds them (image orientation, row 0 = top).
            if let (_, _, geometry) = RecognitionPipeline.locate(image) {
                o.located = true
                let decoded = SquareClassifier.decoded(image)
                let crops = SquareClassifier.windowCrops(decoded, geometry: geometry)
                let probs = SquareClassifier.classify(image, geometry: geometry, net: net)
                for row in 0..<8 {
                    for file in 0..<8 {
                        let idx = c.whiteAtBottom ? row * 8 + file : (7 - row) * 8 + (7 - file)  // White-POV index of this cell
                        let exp = Self.pieceChars.firstIndex(of: expected[idx]) ?? 0
                        let got = probs[row * 8 + file].enumerated().max { $0.element < $1.element }!.offset
                        if got != exp {
                            o.rawWrong.append((Self.square(whiteIndex: idx), expected[idx], Self.pieceChars[got]))
                        }
                        if dumpDir != nil {
                            for k in 0..<SquareClassifier.windowScales.count {
                                dumpCrops[c.group, default: []] += crops[(row * 8 + file) * SquareClassifier.windowScales.count + k]
                                dumpLabels[c.group, default: []].append(UInt8(exp))
                            }
                        }
                    }
                }
                if dumpDir != nil { dumpImages[c.group, default: []].append(c.name) }
            } else if dumpDir != nil {
                dumpMissed[c.group, default: []].append(c.name)
            }

            // Full pipeline, including orientation detection and the position validator.
            var line = "REAL \(c.group) \(c.name): "
            do {
                let result = try await BoardRecognizer().recognize(image)
                o.recognized = true
                o.orientationOK = result.whiteAtBottom == c.whiteAtBottom
                let got = Self.expand(result.placement)
                for i in 0..<64 where got[i] != expected[i] { o.finalWrong.append((Self.square(whiteIndex: i), expected[i], got[i])) }
                o.exact = o.orientationOK && o.finalWrong.isEmpty
                func fmt(_ w: [(square: String, expected: Character, got: Character)]) -> String {
                    w.map { "\($0.square): \($0.expected == "." ? "empty" : String($0.expected))→\($0.got == "." ? "empty" : String($0.got))" }.joined(separator: ", ")
                }
                line += "board located, orientation \(o.orientationOK ? "right" : "WRONG"), "
                line += "wrong squares \(o.finalWrong.count)\(o.finalWrong.isEmpty ? "" : " [\(fmt(o.finalWrong))]"), "
                line += "raw classifier wrong \(o.rawWrong.count)\(o.rawWrong.isEmpty ? "" : " [\(fmt(o.rawWrong))]")"
            } catch BoardRecognitionError.boardNotFound {
                line += "BOARD NOT LOCATED"
            } catch {
                line += "ERROR \(error)"
            }
            print(line)

            if o.located && !o.recognized { XCTFail("\(c.name): locator and pipeline disagree on locating the board") }
            if o.recognized {
                t.located += 1
                if o.orientationOK { t.orientationOK += 1 }
                if o.exact { t.exact += 1 }
                t.finalWrong += o.finalWrong.count
                t.rawWrong += o.rawWrong.count
                for w in o.finalWrong { t.finalConf["\(w.expected)→\(w.got)", default: 0] += 1 }
                for w in o.rawWrong { t.rawConf["\(w.expected)→\(w.got)", default: 0] += 1 }
            }
            totals[c.group] = t
        }

        for group in ["lichess-open", "lichess-unseen", "chesscom"] {
            guard let t = totals[group] else { continue }
            func top(_ d: [String: Int]) -> String {
                d.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(8).map { "\($0.key) x\($0.value)" }.joined(separator: ", ")
            }
            print("REAL TOTAL \(group): boards \(t.boards), located \(t.located), orientation right \(t.orientationOK), exact \(t.exact), wrong squares \(t.finalWrong), raw classifier wrong squares \(t.rawWrong) (wrong squares counted over located boards; empty is '.')")
            print("REAL CONFUSIONS \(group) final: \(top(t.finalConf))")
            print("REAL CONFUSIONS \(group) raw: \(top(t.rawConf))")
        }

        if let dumpDir {
            try writeDump(to: dumpDir, crops: dumpCrops, labels: dumpLabels, images: dumpImages, missed: dumpMissed)
        }

        let open = try XCTUnwrap(totals["lichess-open"])
        XCTAssertGreaterThan(open.boards, 0)
        XCTAssertGreaterThanOrEqual(open.located, Self.baselineLocated, "boards located in lichess-open")
        XCTAssertLessThanOrEqual(open.located - open.orientationOK, Self.baselineOrientationWrong, "orientation errors in lichess-open")
        XCTAssertLessThanOrEqual(open.finalWrong, Self.baselineFinalWrong, "wrong squares in lichess-open after the validator")
        XCTAssertLessThanOrEqual(open.rawWrong, Self.baselineRawWrong, "wrong squares of the raw classifier in lichess-open")
    }

    private func writeDump(to dir: String, crops: [String: [UInt8]], labels: [String: [UInt8]],
                           images: [String: [String]], missed: [String: [String]]) throws {
        let dirURL = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        var groups: [String: Any] = [:]
        let names = Set(crops.keys).union(missed.keys).sorted()
        for g in names {
            try Data(crops[g] ?? []).write(to: dirURL.appendingPathComponent("\(g).u8"))
            try Data(labels[g] ?? []).write(to: dirURL.appendingPathComponent("\(g).lbl"))
            groups[g] = ["images": images[g] ?? [], "not_located": missed[g] ?? [], "crops": (labels[g] ?? []).count]
        }
        let meta: [String: Any] = [
            "layout": "<group>.u8: uint8 NHWC RGB 64x64x3 crops; <group>.lbl: one uint8 class id per crop (same order as <group>.u8)",
            "classes": PieceNet.classLabels,
            "image_size": PieceNet.inputSize,
            "crop_order": "for each image in `images` order, for each cell row-major in IMAGE orientation (row 0 = top, then file left to right), for each window scale k: crop index ((board * 64 + row * 8 + file) * crops_per_square + k)",
            "crops_per_square": SquareClassifier.windowScales.count,
            "window_scales": SquareClassifier.windowScales,
            "aggregation": "softmax probabilities of the crops_per_square crops of a square are averaged (arithmetic mean); the raw prediction is the argmax of the mean. The label is the same for all crops of a square. No position validator is applied (the Swift pipeline runs PositionValidator on top of the raw predictions; the Swift test reports both).",
            "labels": "ground truth for the cell as drawn: class id of the piece on that screen cell, taking the board orientation into account",
            "groups": groups,
        ]
        try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]).write(to: dirURL.appendingPathComponent("meta.json"))
        print("REAL: wrote crops for \(names) to \(dir)")
    }
}
