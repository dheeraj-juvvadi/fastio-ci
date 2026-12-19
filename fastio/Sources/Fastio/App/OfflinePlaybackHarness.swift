import SwiftUI

/// Opt-in debug acceptance surface. Uses real Downloads actions and the real
/// player, with two synthetic profiles, separate persistence and private IPC.
enum OfflinePlaybackHarness {
    static var directory: URL? {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "--fastio-offline-fixture"),
              args.indices.contains(index + 1) else { return nil }
        return URL(fileURLWithPath: args[index + 1], isDirectory: true)
        #else
        return nil
        #endif
    }
    static var isActive: Bool { directory != nil }
    static let profileA = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
    static let profileB = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!

    @MainActor static func prepare() {
        guard let directory else { return }
        do {
            let marker = directory.appendingPathComponent("offline-fixture.marker")
            if FileManager.default.fileExists(atPath: directory.path) {
                guard FileManager.default.fileExists(atPath: marker.path) else {
                    fatalError("Offline fixture directory must be new or carry its fixture marker")
                }
            } else {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try Data().write(to: marker)
            }
            let state = directory.appendingPathComponent("state")
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
            StoreLocation.overrideDirectory = state
            NvpDaemonClient.socketPathOverride = "/tmp/fio-offline-\(ProcessInfo.processInfo.processIdentifier).sock"
            let settingsFile = state.appendingPathComponent("settings.json")
            if !FileManager.default.fileExists(atPath: settingsFile.path) {
                let profiles = [Profile(id: profileA, name: "Fixture A", avatarEmoji: "A", avatarColorHex: "#111111"),
                                Profile(id: profileB, name: "Fixture B", avatarEmoji: "B", avatarColorHex: "#222222")]
                var data = ProfileData()
                // Intentionally hostile preferences: local playback must still stay in-app.
                data.playback.externalPlayerEnabled = true
                data.playback.embeddedPlayerEnabled = false
                data.playback.alwaysResume = false
                let document = AppData(profiles: profiles, activeProfileID: profileA,
                    perProfile: [profileA.uuidString: data, profileB.uuidString: data])
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                try encoder.encode(document).write(to: settingsFile)
            }
            let args = ProcessInfo.processInfo.arguments
            guard let index = args.firstIndex(of: "--fastio-offline-media"), args.indices.contains(index + 1) else {
                fatalError("Provide a synthetic local media file with --fastio-offline-media")
            }
            let media = URL(fileURLWithPath: args[index + 1])
            let size = try media.resourceValues(forKeys: [.fileSizeKey]).fileSize!
            for profile in [profileA, profileB] {
                let folder = state.appendingPathComponent("downloads/profiles/\(profile.uuidString)")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let copy = folder.appendingPathComponent("fixture.mp4")
                if !FileManager.default.fileExists(atPath: copy.path) {
                    try FileManager.default.copyItem(at: media, to: copy)
                }
                let queue = state.appendingPathComponent("downloads-\(profile.uuidString).json")
                if !FileManager.default.fileExists(atPath: queue.path) {
                    let item = DownloadItem(title: "Offline acceptance fixture", itemID: "offline-acceptance",
                        mediaType: "movie", fileName: "fixture.mp4", bytesReceived: Int64(size),
                        bytesTotal: Int64(size), state: .completed)
                    try JSONEncoder().encode([item]).write(to: queue)
                }
            }
        } catch { fatalError("Offline fixture setup failed: \(error)") }
    }
}

struct OfflinePlaybackHarnessView: View {
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var history = WatchHistory.shared
    @ObservedObject private var bridge = PlayerBridge.shared

    var body: some View {
        VStack {
            HStack {
                Button("Fixture A") { settings.selectProfile(id: OfflinePlaybackHarness.profileA) }
                Button("Fixture B") { settings.selectProfile(id: OfflinePlaybackHarness.profileB) }
                Text(settings.activeProfileID == OfflinePlaybackHarness.profileA ? "Active A" : "Active B")
                Text("History: \(history.entry(itemID: "offline-acceptance")?.positionSeconds ?? 0, specifier: "%.2f")")
            }
            DownloadsScreen()
        }
        .overlay { EmbeddedPlayerHost() }
        .onReceive(bridge.telemetryPublisher) { value in
            guard let value else { return }
            print(String(format: "OFFLINE profile=%@ position=%.3f duration=%.3f paused=%@",
                settings.activeProfileID?.uuidString ?? "none", value.position, value.duration,
                value.paused.description))
            fflush(stdout)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            bridge.flushProgress()
            settings.flushPersistence()
        }
    }
}
