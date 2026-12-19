// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "FastioRecs",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FastioRecs", targets: ["FastioRecs"]),
        .executable(name: "recs-cli", targets: ["recs-cli"])
    ],
    targets: [
        .systemLibrary(name: "CSQLite"),
        .target(name: "FastioRecs", dependencies: ["CSQLite"]),
        .executableTarget(name: "recs-cli", dependencies: ["FastioRecs"]),
        .testTarget(name: "FastioRecsTests", dependencies: ["FastioRecs"])
    ],
    swiftLanguageModes: [.v6]
)
