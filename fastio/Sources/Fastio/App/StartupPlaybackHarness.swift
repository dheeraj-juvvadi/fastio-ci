import SwiftUI

/// Explicit local-media validation mode, isolated from the user's stores and
/// launch-time sync. It exercises the production Play bridge and player window.
enum StartupPlaybackHarness {
    static var mediaURL: URL? {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "--fastio-startup-media"),
              args.indices.contains(index + 1) else { return nil }
        let url = URL(fileURLWithPath: args[index + 1])
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
        #else
        return nil
        #endif
    }
    static var isActive: Bool { mediaURL != nil }

    @MainActor static func prepare() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastio-startup-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        StoreLocation.overrideDirectory = directory
        NvpDaemonClient.socketPathOverride = "/tmp/fastio-startup-\(ProcessInfo.processInfo.processIdentifier).sock"
        Settings.shared.playback.embeddedPlayerEnabled = true
        Settings.shared.playback.externalPlayerEnabled = false
        Settings.shared.playback.skipSegmentsEnabled = false
    }
}

struct StartupPlaybackHarnessView: View {
    @MainActor private func play() {
        guard let url = StartupPlaybackHarness.mediaURL else { return }
        let timeline = PlaybackTimeline { message in
            // stdout belongs only to this explicitly requested test process.
            print(message)
            fflush(stdout)
        }
        PlayerBridge.shared.play(stream: Stream(url: url.absoluteString),
            title: "Local startup fixture", itemID: "startup-local-fixture",
            mediaType: .movie, startFromBeginning: true, timeline: timeline)
    }

    var body: some View {
        Button("Play startup fixture", action: play)
        .accessibilityIdentifier("startup-fixture-play")
        .onAppear {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            if ProcessInfo.processInfo.arguments.contains("--fastio-startup-auto") {
                play()
            }
        }
    }
}
