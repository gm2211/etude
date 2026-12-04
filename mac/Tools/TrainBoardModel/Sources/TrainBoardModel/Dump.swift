import Foundation

/// Writes raw datasets for off-machine training (see modal/README.md).
/// Layout: shard-NNN.u8 (N*64*64*3 RGB bytes, NHWC), shard-NNN.lbl (N uint8 labels, label = i % 13),
/// heldout.* (seed 777_001, chessnut) and seen.* (seed 777_002), exactly as `train-cnn` builds its eval sets, plus meta.json.
/// Shard k uses seed seedBase + 1000 * k, so shard seeds never collide with each other or the eval seeds.
func dumpDataset(lila: String, outDir: String, perClass: Int, shardPerClass: Int, seedBase: UInt64) throws {
    guard shardPerClass > 0, perClass % shardPerClass == 0 else { fail("perClass must be a multiple of shardPerClass") }
    let shards = perClass / shardPerClass
    let evalSeeds: [UInt64] = [777_001, 777_002]
    let shardSeeds = (0..<shards).map { seedBase + 1000 * UInt64($0) }
    for s in shardSeeds { for e in evalSeeds where s + 1000 > e && e + 1000 > s { fail("shard seed \(s) too close to eval seed \(e)") } }

    let fm = FileManager.default
    try fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    let sets = try trainingSetNames.map { try loadPieceSet(named: $0, lilaPieceDir: lila) }
    let held = try loadPieceSet(named: heldOutSetName, lilaPieceDir: lila)
    let trainRenderer = SampleRenderer(sets: sets, themes: { randomTheme(&$0) })
    let heldRenderer = SampleRenderer(sets: [held], themes: { _ in heldOutTheme })

    func write(_ ds: Dataset, _ name: String) throws {
        try ds.pixels.withUnsafeBufferPointer { try Data(buffer: $0).write(to: URL(fileURLWithPath: "\(outDir)/\(name).u8")) }
        try Data(ds.labels.map { UInt8($0) }).write(to: URL(fileURLWithPath: "\(outDir)/\(name).lbl"))
    }
    let t0 = Date()
    let heldSet = generateDataset(perClass: 150, seed: 777_001, renderer: heldRenderer, heldOut: held)
    let seenSet = generateDataset(perClass: 100, seed: 777_002, renderer: trainRenderer)
    try write(heldSet, "heldout")
    try write(seenSet, "seen")
    var total = heldSet.count + seenSet.count
    for (k, seed) in shardSeeds.enumerated() {
        let ds = generateDataset(perClass: shardPerClass, seed: seed, renderer: trainRenderer)
        try write(ds, String(format: "shard-%03d", k))
        total += ds.count
        let el = Date().timeIntervalSince(t0)
        print(String(format: "shard %d/%d seed %llu  %d samples total  %.0fs  %.0f samples/s  mem %d MB", k + 1, shards, seed, total, el, Double(total) / el, Int(memoryGuard("dump"))))
    }
    let env = ProcessInfo.processInfo.environment
    let meta: [String: Any] = [
        "classes": classLabels,
        "image_size": sampleSize,
        "channels": 3,
        "layout": "NHWC uint8 RGB; labels uint8, label = index % 13 within each file",
        "shard_per_class": shardPerClass,
        "shards": shards,
        "shard_samples": shardPerClass * classLabels.count,
        "shard_seeds": shardSeeds.map { Int($0) },
        "heldout": ["file": "heldout", "seed": 777_001, "per_class": 150, "count": heldSet.count, "piece_set": heldOutSetName] as [String: Any],
        "seen": ["file": "seen", "seed": 777_002, "per_class": 100, "count": seenSet.count] as [String: Any],
        "training_sets": trainingSetNames,
        "seed_formula": "SplitMix64(seed * 1_000_003 + i) per sample i",
        "etude_git_sha": env["ETUDE_GIT_SHA"] ?? "unknown",
        "lila_git_sha": env["LILA_GIT_SHA"] ?? "unknown",
    ]
    try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: "\(outDir)/meta.json"))
    print("dumped \(shards) shards + eval sets to \(outDir)")
}
