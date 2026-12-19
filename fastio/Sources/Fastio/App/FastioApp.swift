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
        // Cache readiness is independent of account discovery. A slow discovery
        // response must not delay warming the daemon for the first Play click.
        Task { await NvpDaemonClient.shared.start() }
        MainActor.assumeIsolated { NotificationService.shared.installAtLaunch() }
        // Scrobbling and tracker sync follow playback from launch, not from
        // whenever a settings screen happens to be opened. Idempotent.
        Task { @MainActor in
            CrashReporting.shared.start()
            DiscordPresence.shared.start()
            ControllerNavigation.shared.start()
            TrackingSyncService.shared.start()
            ForYouHost.shared.start()
            TitleIndexWarmer.shared.start()
            SpotlightIndexer.shared.start()
            // Discovery once per launch; a restored account then auto-restores
            // profiles (AppGate behaviour) instead of waiting for the button.
            await BackendConfiguration.shared.refreshFromDiscoveryIfNeeded()
            ProfileRestore.shared.start()
            // Episode release alerts are local (no push backend): re-book them
            // on every launch so air-date changes land without user action.
            await EpisodeReleaseScheduler.shared.refresh()
            DownloadManager.shared.resumeQueue()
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
                AppGateView()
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
