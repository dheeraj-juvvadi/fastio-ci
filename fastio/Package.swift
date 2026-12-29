// swift-tools-version: 5.10
import PackageDescription
import Foundation

// libass reads every file under osd-fonts-dir. Keep that directory free of
// poster and onboarding assets. Source-only CI includes a resource marker.
let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let bundledResources = packageRoot.appendingPathComponent("Sources/Fastio/Resources")
let appResources: [Resource] = FileManager.default.fileExists(
    atPath: bundledResources.appendingPathComponent("Fonts").path
) ? [.copy("Resources/Fonts"), .copy("Resources/Controller"), .copy("Resources/NuvioStrings"),
     .process("Resources/Marks"), .process("Resources/Onboarding")]
  : [.process("Resources")]

// The source snapshot may omit Markdown files next to the updater headers.
let updaterDocs = ["upstream/LICENSE.txt", "upstream/PROVENANCE.md"].filter {
    FileManager.default.fileExists(atPath: packageRoot.appendingPathComponent("Sources/CReleaseUpdater/\($0)").path)
}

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
        .target(name: "FastioControlKit"),
        .target(name: "FastioRecsBridge", dependencies: [.product(name: "FastioRecs", package: "engine")]),
        .executableTarget(
            name: "fastio-recs-worker",
            dependencies: ["FastioRecsBridge", .product(name: "FastioRecs", package: "engine")],
            path: "Sources/FastioRecsWorker"
        ),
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
            exclude: updaterDocs, publicHeadersPath: "include",
            linkerSettings: [.linkedFramework("Foundation"), .linkedFramework("Security")]
        ),
        .executableTarget(
            name: "Fastio",
            dependencies: ["FastioControlKit", "CMPV", "CSceneDecode", "CNuvioEngine", "CReleaseUpdater", "FastioRecsBridge", .product(name: "FastioRecs", package: "engine")],
            path: "Sources/Fastio",
            resources: appResources,
            swiftSettings: appIntentsFlags
        ),
        .executableTarget(name: "fastioctl", dependencies: ["FastioControlKit"], path: "Sources/fastioctl"),
        .testTarget(
            name: "FastioTests",
            dependencies: [
                "Fastio", "FastioControlKit", "CMPV", "CReleaseUpdater", "FastioRecsBridge",
                .product(name: "FastioRecs", package: "engine")
            ],
            path: "Tests/FastioTests"
        )
    ]
)
