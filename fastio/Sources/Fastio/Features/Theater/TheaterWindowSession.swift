import AppKit
import Combine

/// Retained by EmbeddedPlayerWindowController until the next presentation.
/// Only the actual host window is eligible. Never look up a frontmost window,
/// activate the app, change a display setting or replace a window delegate.
@MainActor
final class TheaterWindowSession {
    private weak var window: NSWindow?
    private var presentation: TheaterPresentation
    private var observers = Set<AnyCancellable>()
    private var entryTimeout: Task<Void, Never>?

    init?(window: NSWindow, sessionID: UUID, profileID: UUID?, preference: KeyPath<PlaybackSettings, Bool>) {
        guard !IsolatedRun.isActive, !OfflinePlaybackHarness.isActive,
              !StartupPlaybackHarness.isActive, !SnapshotHarness.isActive else { return nil }
        let settings = Settings.shared
        guard let profile = settings.activeProfile,
              !profile.isLocked || settings.sessionProfileID == profile.id,
              let presentation = TheaterPresentation(
                sessionID: sessionID, profileID: profileID, activeProfileID: profile.id,
                enabled: settings.playback[keyPath: preference],
                initiallyFullScreen: window.styleMask.contains(.fullScreen)
              ) else { return nil }
        self.presentation = presentation
        guard !presentation.isFinished else { return }
        self.window = window

        observeWindow(window)
        settings.$activeProfileID.removeDuplicates().dropFirst()
            .sink { [weak self] _ in self?.finish() }.store(in: &observers)
        settings.$sessionProfileID.removeDuplicates().dropFirst()
            .sink { [weak self] _ in self?.finish() }.store(in: &observers)
        let owner = profile.id
        settings.$profiles.map { $0.first { $0.id == owner }?.isLocked }
            .removeDuplicates().dropFirst()
            .sink { [weak self] _ in self?.finish() }.store(in: &observers)
        PlaybackStore.shared.$settings.map { $0[keyPath: preference] }
            .removeDuplicates().dropFirst()
            .sink { [weak self] _ in self?.finish() }.store(in: &observers)
        AuthStore.shared.$state.map(\.userId).removeDuplicates().dropFirst()
            .sink { [weak self] _ in self?.finish() }.store(in: &observers)
    }

    deinit { entryTimeout?.cancel() }

    func playbackBegan(sessionID: UUID) {
        guard let window, !presentation.isFinished else { return }
        let eligible = NSApp?.isActive == true && window.isKeyWindow && window.isVisible
            && !window.isMiniaturized && !window.inLiveResize && window.attachedSheet == nil
            && !window.styleMask.contains(.fullScreen) && !window.collectionBehavior.contains(.fullScreenNone)
        guard presentation.requestEntry(sessionID: sessionID, canEnter: eligible) else {
            detachIfFinished()
            return
        }

        // AppKit can reject a transition during another gesture. Never retry
        // or attribute a much later manual entry to our unconfirmed request.
        entryTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard let self, self.presentation.awaitingEntry else { return }
            self.relinquish()
        }
        window.toggleFullScreen(nil)
    }

    /// Stop, opt-out, profile change, or moving the video into PiP. This can
    /// run twice if playback ends while the first transition is still in flight.
    func finish() {
        guard let window else {
            relinquish()
            return
        }
        let shouldExit = presentation.finish(isFullScreen: window.styleMask.contains(.fullScreen))
        detachIfFinished()
        if shouldExit { window.toggleFullScreen(nil) }
    }

    /// Manual window controls take precedence for the rest of this session.
    func relinquish() {
        presentation.relinquish()
        detachIfFinished()
    }

    private func observeWindow(_ window: NSWindow) {
        let center = NotificationCenter.default
        center.publisher(for: NSWindow.willEnterFullScreenNotification, object: window)
            .sink { [weak self] _ in
                self?.presentation.willEnter()
                self?.detachIfFinished()
            }.store(in: &observers)
        center.publisher(for: NSWindow.didEnterFullScreenNotification, object: window)
            .sink { [weak self] _ in self?.didEnter() }.store(in: &observers)
        for name in [NSWindow.willExitFullScreenNotification, NSWindow.didExitFullScreenNotification,
                     NSWindow.willCloseNotification] {
            center.publisher(for: name, object: window)
                .sink { [weak self] _ in self?.relinquish() }.store(in: &observers)
        }
        center.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in self?.relinquish() }.store(in: &observers)
    }

    private func didEnter() {
        entryTimeout?.cancel()
        entryTimeout = nil
        if presentation.didEnter() {
            // Don't nest a new transition inside AppKit's did-enter callback.
            DispatchQueue.main.async { [weak self] in self?.finish() }
        }
        detachIfFinished()
    }

    private func detachIfFinished() {
        guard presentation.isFinished else { return }
        entryTimeout?.cancel()
        entryTimeout = nil
        observers.removeAll()
        window = nil
    }
}
