// swift-tools-version: 6.0
import PackageDescription

// Stockfish 18 running in-process (iOS apps may not spawn processes). Build the binary first:
//   ios/scripts/build-stockfish-ios.sh
let package = Package(
    name: "StockfishKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "StockfishKit", targets: ["StockfishKit"])],
    dependencies: [.package(path: "../../../mac/Packages/ChessCore")],
    targets: [
        .binaryTarget(name: "CStockfish", path: "../../vendor/Stockfish.xcframework"),
        .target(
            name: "StockfishKit",
            dependencies: ["CStockfish"],
            linkerSettings: [.linkedLibrary("c++")]
        ),
        .testTarget(name: "StockfishKitTests", dependencies: ["StockfishKit", "ChessCore"]),
    ]
)
