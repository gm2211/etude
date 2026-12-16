// swift-tools-version: 6.0
import PackageDescription

// Bring-your-own-subscription LLM layer (ChatGPT, Claude, Grok sign-in plus API-key providers) in Swift, so the
// iOS app can do what the Mac app's Node sidecar does: OAuth sign-in, Keychain-held tokens, live model lists and
// streaming answers, all straight from the device to each provider.
let package = Package(
    name: "BYOSKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "BYOSKit", targets: ["BYOSKit"])],
    targets: [
        .target(name: "BYOSKit"),
        // Checks the real provider endpoints without credentials: byos-probe
        .executableTarget(name: "byos-probe", dependencies: ["BYOSKit"]),
        .testTarget(name: "BYOSKitTests", dependencies: ["BYOSKit"], resources: [.copy("Resources/xai-oauth.json")]),
    ],
    swiftLanguageModes: [.v6]
)
