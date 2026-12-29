import AppKit
import Combine
import Dispatch
import SwiftUI

// fastio — native macOS client for the Stremio addon protocol.
//
// Entry point. Uses `@main` (the legacy top-level `main.swift` was removed in
// this rewrite) so the bundled JetBrains Sans faces can be registered with
// CoreText before any view is built.

@main
struct FastioApp: App {
    init() {
        if OfflinePlaybackHarness.isActive {
            OfflinePlaybackHarness.prepare()
            FontRegistrar.registerBundledFonts()
            return
        }
        if StartupPlaybackHarness.isActive {
            StartupPlaybackHarness.prepare()
            FontRegistrar.registerBundledFonts()
            return
        }
        if IsolatedRun.isActive {
            IsolatedRun.prepare()
            FontRegistrar.registerBundledFonts()
            Task { @MainActor in IsolatedRun.run() }
            return
        }
        if SnapshotHarness.isActive {
            // Before AppKit finishes launching: no Dock icon, no menu bar, no
            // activation. A capture must never interrupt whoever is at the Mac.
            NSApplication.shared.setActivationPolicy(.prohibited)
            SnapshotHarness.prepare()
            FontRegistrar.registerBundledFonts()
            Task { @MainActor in await SnapshotHarness.run() }
            return
        }
        OnboardingLaunch.shared.prepare()
        FontRegistrar.registerBundledFonts()
        // Settings exports the selected profile's NVP_* variables synchronously.
        // Start the daemon immediately after that, independent of discovery,
        // history and library reads, or when the first window becomes visible.
        _ = Settings.shared
        Task.detached(priority: .userInitiated) { await NvpDaemonClient.shared.start() }
        MainActor.assumeIsolated { NotificationService.shared.installAtLaunch() }
        Task { @MainActor in
            CrashReporting.shared.start()
            ControllerNavigation.shared.start()
            ForYouHost.shared.start()
            TitleIndexWarmer.shared.start()
            // Observe auth even when discovery is slow. Requests with no cached
            // configuration already join the backend's single discovery task.
            ProfileRestore.shared.start()
            await BackendConfiguration.shared.refreshFromDiscoveryIfNeeded()
        }
    }

    var body: some Scene {
        WindowGroup("fastio") {
            if OfflinePlaybackHarness.isActive {
                OfflinePlaybackHarnessView()
                    .frame(minWidth: 1024, minHeight: 680)
                    .preferredColorScheme(.dark)
            } else if StartupPlaybackHarness.isActive {
                StartupPlaybackHarnessView()
                    .frame(minWidth: 1024, minHeight: 680)
                    .overlay { EmbeddedPlayerHost() }
            } else if SnapshotHarness.isActive {
                SnapshotLaunchView()
                    .frame(minWidth: 1024, minHeight: 680)
                    .preferredColorScheme(.dark)
            } else {
                AppGateView(onInteractiveRoute: InteractiveLaunchServices.shared.routeMounted)
                    .modifier(SubtitleSyncPresentation())
                    .background(WindowChromeConfigurator())
                    .frame(minWidth: 1024, minHeight: 680)
                    .overlay { EmbeddedPlayerHost() }
                    .preferredColorScheme(.dark)
            }
        }
        // Captures make their own offscreen windows; the app's never opens.
        .defaultLaunchBehavior(SnapshotHarness.isActive || IsolatedRun.isActive ? .suppressed : .automatic)
        .restorationBehavior(SnapshotHarness.isActive || IsolatedRun.isActive ? .disabled : .automatic)
        .defaultSize(width: 1440, height: 900)
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)

        .commands { IntroDBPlayerCommands() }

        Window("Submit timestamps", id: "introdb-timestamps") {
            IntroDBSubmissionWindow()
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .defaultSize(width: 450, height: 340)

        Window("Cast Controls", id: "cast-controls") {
            CastControlsWindow()
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .defaultSize(width: 460, height: 320)
        .windowResizability(.contentMinSize)
    }
}

/// Shared across windows. Only the normal app gate has this callback, so
/// snapshots and playback harnesses never start live services by mounting UI.
@MainActor
final class InteractiveLaunchServices {
    static let shared = InteractiveLaunchServices { InteractiveLaunchServices.startLive() }

    private static func startLive() {
        DiscordPresence.shared.start()
        SpotlightIndexer.shared.start()
        DownloadManager.shared.resumeQueue()
        // A fast route can beat the history read. Observe the current value
        // and any replacement, after willSet, without retaining its array.
        shared.historyReady = WatchHistory.shared.$entries
            .map { _ in () }
            .receive(on: DispatchQueue.main)
            .filter { _ in Settings.shared.launchHistoryReady }
            .prefix(1)
            .sink { _ in
                TrackingSyncService.shared.start()
                shared.trackingStarted = true
                Task { @MainActor in await EpisodeReleaseScheduler.shared.refresh() }
            }
    }

    private var start: (@MainActor @Sendable () -> Void)?
    private var historyReady: AnyCancellable?
    private(set) var started = false
    private(set) var trackingStarted = false

    init(start: @escaping @MainActor @Sendable () -> Void) { self.start = start }

    func routeMounted() {
        guard let start else { return }
        self.start = nil
        // Leave the appearance transaction before starting any optional work.
        DispatchQueue.main.async {
            self.started = true
            start()
        }
    }
}
