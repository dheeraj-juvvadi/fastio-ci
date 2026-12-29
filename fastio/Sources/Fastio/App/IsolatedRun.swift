import AppKit
import SwiftUI

/// The real app shell against a throwaway store, for end-to-end checks of the
/// control interface: `--fastio-isolated <dir> [--fastio-isolated-media <file>]`.
/// Nothing appears on any display and nothing can take focus. The folder must be
/// new or carry this mode's own marker, so it can never be pointed at real data.
enum IsolatedRun {
    nonisolated static var directory: URL? {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "--fastio-isolated"), args.indices.contains(index + 1),
              !args[index + 1].hasPrefix("--") else { return nil }
        return URL(fileURLWithPath: args[index + 1], isDirectory: true).standardizedFileURL
    }
    nonisolated static var isActive: Bool { ProcessInfo.processInfo.arguments.contains("--fastio-isolated") }
    static let profile = Profile(id: UUID(uuidString: "FA571000-0000-4000-8000-0000000000A1")!,
                                 name: "Control test", avatarEmoji: "T", avatarColorHex: "#444444")
    static let other = Profile(id: UUID(uuidString: "FA571000-0000-4000-8000-0000000000B2")!,
                               name: "Second profile", avatarEmoji: "S", avatarColorHex: "#555555")
    @MainActor private(set) static var window: NSWindow?

    @MainActor static func prepare() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        guard let directory else { fatalError("--fastio-isolated needs a folder") }
        let marker = directory.appendingPathComponent("fastio-isolated.marker")
        let files = FileManager.default
        do {
            if files.fileExists(atPath: directory.path) {
                guard files.fileExists(atPath: marker.path) else { fatalError("The isolated folder must be new or carry its marker") }
            } else {
                try files.createDirectory(at: directory, withIntermediateDirectories: true)
                try Data().write(to: marker)
            }
            StoreLocation.overrideDirectory = directory
            ResponseCache.diskDirectoryOverride = directory.appendingPathComponent("responses", isDirectory: true)
            NvpDaemonClient.socketPathOverride = "/tmp/fio-isolated-\(ProcessInfo.processInfo.processIdentifier).sock"
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let settings = directory.appendingPathComponent("settings.json")
            if !files.fileExists(atPath: settings.path) {
                var data = ProfileData()
                data.playback.embeddedPlayerEnabled = true
                data.playback.skipSegmentsEnabled = false
                data.playback.alwaysResume = false
                try encoder.encode(AppData(profiles: [profile, other], activeProfileID: profile.id,
                    perProfile: [profile.id.uuidString: data, other.id.uuidString: data])).write(to: settings)
                try encoder.encode(profile.id).write(to: directory.appendingPathComponent("legacy-library-owner.json"))
                // Only the first profile allows control.
                try JSONEncoder().encode([profile.id.uuidString: AgentAccess.control])
                    .write(to: directory.appendingPathComponent("agent-control.json"))
            }
            let args = ProcessInfo.processInfo.arguments
            if let index = args.firstIndex(of: "--fastio-isolated-media"), args.indices.contains(index + 1) {
                let media = URL(fileURLWithPath: args[index + 1])
                let folder = directory.appendingPathComponent("downloads/profiles/\(profile.id.uuidString)")
                try files.createDirectory(at: folder, withIntermediateDirectories: true)
                let copy = folder.appendingPathComponent("fixture.mp4")
                if !files.fileExists(atPath: copy.path) { try files.copyItem(at: media, to: copy) }
                let size = try copy.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                let item = DownloadItem(title: "Control fixture", itemID: "tt0000001", mediaType: "movie", fileName: "fixture.mp4",
                                        bytesReceived: Int64(size), bytesTotal: Int64(size), state: .completed)
                try JSONEncoder().encode([item]).write(to: directory.appendingPathComponent("downloads-\(profile.id.uuidString).json"))
                let history = directory.appendingPathComponent("history", isDirectory: true)
                try files.createDirectory(at: history, withIntermediateDirectories: true)
                let row = WatchHistoryEntry(id: "tt0000001", itemID: "tt0000001", mediaType: "movie", title: "Control fixture",
                                            positionSeconds: 5, durationSeconds: 240, updatedAt: Date().addingTimeInterval(-3600))
                let file = history.appendingPathComponent("\(profile.id.uuidString.lowercased()).json")
                if !files.fileExists(atPath: file.path) { try encoder.encode([row]).write(to: file) }
            }
        } catch { fatalError("Isolated setup failed: \(error)") }
    }

    @MainActor static func run() {
        let size = CGSize(width: 1440, height: 900)
        let root = AppShell().overlay { EmbeddedPlayerHost() }.frame(width: size.width, height: size.height)
        let window = OffscreenWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                                     backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: root)
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.stationary, .ignoresCycle, .fullScreenNone]
        window.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
        guardDisplays()
        window.orderBack(nil)
        self.window = window
        print("FASTIO-ISOLATED ready \(AgentProtocol.socketURL.path)")
        fflush(stdout)
    }

    /// The player looks for a window that can become main, and opens a visible
    /// one of its own if there is none. This one qualifies but never comes forward.
    private final class OffscreenWindow: NSWindow, OffscreenPlaybackDestination {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { true }
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
        override func makeKeyAndOrderFront(_ sender: Any?) {}
        override func orderFront(_ sender: Any?) {}
        override func orderFrontRegardless() {}
        override func toggleFullScreen(_ sender: Any?) {}
        override func center() {}
        // AppKit rescues "lost" windows onto a display; this one is meant to be lost.
        private func pinned(_ frame: NSRect) -> NSRect { NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: frame.size) }
        override func setFrame(_ frameRect: NSRect, display flag: Bool) { super.setFrame(pinned(frameRect), display: flag) }
        override func setFrame(_ frameRect: NSRect, display displayFlag: Bool, animate animateFlag: Bool) {
            super.setFrame(pinned(frameRect), display: displayFlag, animate: false)
        }
        override func setFrameOrigin(_ point: NSPoint) { super.setFrameOrigin(NSPoint(x: -30_000, y: -30_000)) }
        override func setFrameTopLeftPoint(_ point: NSPoint) {}
    }

    /// Last resort: a window that reaches a display ends the run at once.
    @MainActor private static func guardDisplays() {
        let check = { @MainActor in
            guard let exposed = NSApplication.shared.windows.first(where: { candidate in
                candidate.isVisible && NSScreen.screens.contains { $0.frame.intersects(candidate.frame) }
            }) else { return }
            FileHandle.standardError.write(Data("FASTIO-ISOLATED stopped: \(type(of: exposed)) at \(exposed.frame) reached a display\n".utf8))
            exit(70)
        }
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification,
                     NSWindow.didBecomeMainNotification, NSWindow.didChangeOcclusionStateNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in MainActor.assumeIsolated { check() } }
        }
        let timer = Timer(timeInterval: 0.02, repeats: true) { _ in MainActor.assumeIsolated { check() } }
        RunLoop.main.add(timer, forMode: .common)
    }
}
