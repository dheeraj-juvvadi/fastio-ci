// swift-tools-version: 5.10
import PackageDescription
import Foundation

// libass reads every file under osd-fonts-dir. Keep that directory free of
// poster and onboarding assets. Source-only CI includes a resource marker.
let bundledResources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("Sources/Fastio/Resources")
let appResources: [Resource] = FileManager.default.fileExists(
    atPath: bundledResources.appendingPathComponent("Fonts").path
) ? [.copy("Resources/Fonts"), .process("Resources/Marks"), .process("Resources/Onboarding")]
  : [.process("Resources")]

// Release packaging only (scripts/build_dmg.sh): emit App Intents const values
// so Siri and Shortcuts can see the intents. Unset for debug builds and tests.
let appIntentsFlags: [SwiftSetting] = ProcessInfo.processInfo.environment["FASTIO_APPINTENTS_CONSTVALS"].map {
    [.unsafeFlags(["-emit-const-values-path", $0, "-Xfrontend", "-const-gather-protocols-file",
                   "-Xfrontend", ProcessInfo.processInfo.environment["FASTIO_APPINTENTS_PROTOCOLS"] ?? ""])]
} ?? []

let package = Package(
    name: "fastio",
    platforms: [
        .macOS("26.0")
    ],
    products: [
        .executable(name: "fastio", targets: ["Fastio"]),
        .executable(name: "fastioctl", targets: ["fastioctl"])
    ],
    dependencies: [.package(path: "../engine")],
    targets: [
        .target(name: "FastioRecsBridge", dependencies: [.product(name: "FastioRecs", package: "engine")]),
        .executableTarget(name: "fastio-recs-worker", dependencies: ["FastioRecsBridge"], path: "Sources/FastioRecsWorker"),
        .systemLibrary(
            name: "CMPV",
            path: "Sources/CMPV",
            pkgConfig: "mpv",
            providers: [.brew(["mpv"])]
        ),
        .systemLibrary(name: "CAVFormat", pkgConfig: "libavformat", providers: [.brew(["ffmpeg"])]),
        .target(
            name: "CSceneDecode", dependencies: ["CAVFormat"],
            linkerSettings: [.linkedLibrary("avcodec"), .linkedLibrary("avutil"), .linkedLibrary("swscale")]
        ),
        .target(
            name: "CNuvioEngine", path: "Sources/CNuvioEngine",
            exclude: ["vendor"], publicHeadersPath: "include"
        ),
        .target(
            name: "CReleaseUpdater", path: "Sources/CReleaseUpdater",
            exclude: ["upstream/LICENSE.txt", "upstream/PROVENANCE.md"], publicHeadersPath: "include",
            linkerSettings: [.linkedFramework("Foundation"), .linkedFramework("Security")]
        ),
        .executableTarget(
            name: "Fastio",
            dependencies: ["CMPV", "CSceneDecode", "CNuvioEngine", "CReleaseUpdater", "FastioRecsBridge", .product(name: "FastioRecs", package: "engine")],
            path: "Sources/Fastio",
            resources: appResources,
            swiftSettings: appIntentsFlags
        ),
        .executableTarget(name: "fastioctl", path: "Sources/fastioctl"),
        .testTarget(name: "FastioTests", dependencies: ["Fastio"], path: "Tests/FastioTests")
    ]
)
