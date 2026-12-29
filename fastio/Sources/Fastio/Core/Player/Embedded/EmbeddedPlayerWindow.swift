import AppKit

/// Shows the embedded player inside the app's main window, as an overlay on
/// top of the SwiftUI content. Back, Esc (when not full screen), ⌘W, q and
/// closing the window end the session. Full screen acts on the main window.
@MainActor
final class EmbeddedPlayerWindowController: NSObject {
    static let shared = EmbeddedPlayerWindowController()

    private weak var hostWindow: NSWindow?
    /// Only set when no app window was found and we had to open one.
    private var ownedWindow: NSWindow?
    private var overlay: EmbeddedPlayerOverlay?
    private var presentedSession: UUID?
    private var mpv: EmbeddedMPV?
    private var keyMonitor: Any?
    private var observers: [NSObjectProtocol] = []
    private var pip: PlayerPictureInPicture?
    private var systemPiP: SystemPictureInPicture?
    private var pipPlaceholder: NSView?
    private var lastPlayback: NowPlayingSnapshot?
    var isPictureInPicture: Bool { pip != nil || systemPiP != nil }
    /// True while the macOS system PiP window (not the fallback panel) shows the video.
    var isSystemPictureInPicture: Bool { systemPiP?.isActive == true }
    private var wasFullscreen = false
    private(set) var theater: TheaterWindowSession?
    private var hidToolbar = false
    var onClose: (() -> Void)?

    var isVisible: Bool { overlay != nil }

    func present(mpv: EmbeddedMPV, title: String, captions: PlayerCaptionChoices? = nil,
                 sessionID: UUID, profileID: UUID?, identity: PlaybackIdentity? = nil) {
        if let overlay, self.mpv === mpv, let hostWindow {
            overlay.sleepTimer.cancel()
            overlay.title = title
            if let pip { pip.title = title; pip.showPanel() }
            else { hostWindow.makeKeyAndOrderFront(nil) }
            return
        }
        if overlay != nil { close() }
        let appWindow = Self.appWindow()
        let window = appWindow ?? makeFallbackWindow()
        let overlay = EmbeddedPlayerOverlay(mpv: mpv, title: title)
        presentedSession = sessionID
        if let identity, Settings.shared.appearance.interfaceTheme == .nuvio {
            overlay.configureDesktop(identity: identity, session: sessionID)
        }
        overlay.configureCaptions(captions)
        overlay.onBack = { [weak self] in self?.closeFromUser() }
        if appWindow != nil {
            // Shown through SwiftUI (EmbeddedPlayerHost) so the hosting view
            // delivers clicks to it. As a raw subview of NSHostingView, its
            // gesture recognizers swallowed every click on the player.
            EmbeddedPlayerPresenter.shared.overlay = overlay
            // The window toolbar sits above all content and cut off the top
            // of the video, so it is hidden while playing.
            if let toolbar = window.toolbar, toolbar.isVisible {
                toolbar.isVisible = false
                hidToolbar = true
            }
        } else {
            window.contentView = overlay
            window.makeKeyAndOrderFront(nil)
        }
        hostWindow = window
        self.overlay = overlay
        self.mpv = mpv
        wasFullscreen = window.styleMask.contains(.fullScreen)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        mpv.onFullscreenChanged = { [weak self] fullscreen in self?.mpvReportedFullscreen(fullscreen) }
        pushFullscreen(window.styleMask.contains(.fullScreen))
        installMonitors(for: window)
        theater = ownedWindow == nil
            ? TheaterWindowSession(window: window, sessionID: sessionID, profileID: profileID,
                                   preference: \.theaterMode)
            : nil
    }

    /// Called by the session; does not call `onClose`.
    func close() { teardown(notify: false) }

    func openMenu(_ route: PlaybackPanelRoute) -> Bool {
        guard let overlay, !overlay.controlsLocked, route.sessionID == presentedSession,
              !isPictureInPicture, route.current else { return false }
        overlay.openMenu(route)
        return true
    }

    @discardableResult
    func setPictureInPicture(_ enabled: Bool) -> Bool {
        guard let overlay, let hostWindow, let mpv else { return false }
        if enabled == isPictureInPicture { return true }
        if enabled {
            overlay.dismissCatalog()
            theater?.finish()
        }
        // AVKit doesn't host custom controls. Only use the floating window
        // when this particular file has a timed skip action to preserve.
        if enabled, !overlay.hasTimedSkipControls, SystemPictureInPicture.isSupported, !IsolatedRun.isActive,
           SystemPictureInPicture.validGeometry(overlay.playerView.frame) {
            _ = overlay.dismissMenu()
            startSystemPictureInPicture(overlay: overlay, mpv: mpv)
            return true
        }
        if !enabled, systemPiP != nil {
            stopSystemPictureInPicture()
            return true
        }
        return setPanelPictureInPicture(enabled, overlay: overlay, hostWindow: hostWindow, mpv: mpv)
    }

    /// The pre-existing floating panel: used for isolated runs and whenever
    /// system PiP is unavailable or fails to start.
    private func setPanelPictureInPicture(_ enabled: Bool, overlay: EmbeddedPlayerOverlay,
                                          hostWindow: NSWindow, mpv: EmbeddedMPV) -> Bool {
        if enabled {
            _ = overlay.dismissMenu()
            let window = PlayerPictureInPicture(video: overlay.playerView, source: hostWindow,
                title: overlay.title, aspect: overlay.aspect, paused: overlay.paused ?? false)
            pip = window
            overlay.attachSkipControl(in: window.contentView)
            window.restore = { [weak self] in _ = self?.setPictureInPicture(false) }
            overlay.onAspect = { [weak window] in window?.updateRatio($0) }
            overlay.onPause = { [weak window] in window?.setPaused($0) }
            mpv.setProperty("user-data/fastio-pip", "1")
            for (key, value) in VideoSizing.fit.playerProperties { mpv.setProperty(key, value) }
            if ownedWindow != nil { hostWindow.orderOut(nil) }
            else {
                EmbeddedPlayerPresenter.shared.overlay = nil
                if hidToolbar { hostWindow.toolbar?.isVisible = true }
            }
            window.showPanel()
        } else {
            dismissPictureInPicture()
            overlay.attachSkipControl()
            overlay.restoreVideoView()
            if ownedWindow == nil {
                EmbeddedPlayerPresenter.shared.overlay = overlay
                if hidToolbar { hostWindow.toolbar?.isVisible = false }
            }
            if !IsolatedRun.isActive {
                if hostWindow.isMiniaturized { hostWindow.deminiaturize(nil) }
                hostWindow.makeKeyAndOrderFront(nil)
            }
            hostWindow.makeFirstResponder(overlay.playerView)
            for (key, value) in Settings.shared.playback.videoSizing.playerProperties { mpv.setProperty(key, value) }
            mpv.setProperty("user-data/fastio-pip", "0")
            mpv.scriptMessage("fastio-activity", "")
        }
        return true
    }

    // MARK: System Picture in Picture

    private func startSystemPictureInPicture(overlay: EmbeddedPlayerOverlay, mpv: EmbeddedMPV) {
        let state = lastPlayback.map(PiPPlaybackState.init) ?? PiPPlaybackState(paused: overlay.paused ?? false)
        let system = SystemPictureInPicture(mpv: mpv, aspect: overlay.aspect, state: state)
        systemPiP = system
        let host = system.hostView
        host.frame = overlay.playerView.frame
        host.autoresizingMask = [.width, .height]
        overlay.addSubview(host, positioned: .above, relativeTo: overlay.playerView)
        system.layout()
        system.onStarted = { [weak self] in self?.showPictureInPicturePlaceholder() }
        system.onStopped = { [weak self] in self?.finishSystemPictureInPicture() }
        system.onFailed = { [weak self] in
            guard let self, self.systemPiP === system else { return }
            self.finishSystemPictureInPicture()
            if let overlay = self.overlay, let window = self.hostWindow, let mpv = self.mpv {
                _ = self.setPanelPictureInPicture(true, overlay: overlay, hostWindow: window, mpv: mpv)
            }
        }
        mpv.setProperty("user-data/fastio-pip", "1")
        system.start()
    }

    private func stopSystemPictureInPicture() {
        systemPiP?.stop()
        finishSystemPictureInPicture()
    }

    /// Back to the in-app player; idempotent.
    private func finishSystemPictureInPicture() {
        guard let system = systemPiP else { return }
        systemPiP = nil
        system.onStarted = nil; system.onStopped = nil; system.onFailed = nil
        system.stop()
        pipPlaceholder?.removeFromSuperview()
        pipPlaceholder = nil
        guard let mpv, let hostWindow, let overlay else { return }
        mpv.setProperty("user-data/fastio-pip", "0")
        mpv.onUpdate?()
        if !IsolatedRun.isActive {
            if hostWindow.isMiniaturized { hostWindow.deminiaturize(nil) }
            hostWindow.makeKeyAndOrderFront(nil)
        }
        hostWindow.makeFirstResponder(overlay.playerView)
        mpv.scriptMessage("fastio-activity", "")
    }

    /// AVKit's convention for a source view whose video is in PiP.
    private func showPictureInPicturePlaceholder() {
        guard let overlay, pipPlaceholder == nil else { return }
        let placeholder = PictureInPicturePlaceholder(frame: overlay.bounds)
        placeholder.autoresizingMask = [.width, .height]
        placeholder.onRestore = { [weak self] in _ = self?.setPictureInPicture(false) }
        overlay.addSubview(placeholder, positioned: .above, relativeTo: systemPiP?.hostView ?? overlay.playerView)
        pipPlaceholder = placeholder
    }

    /// Session state for the PiP window; called only when the state changed.
    func playbackChanged(_ snapshot: NowPlayingSnapshot) {
        lastPlayback = snapshot
        systemPiP?.update(PiPPlaybackState(snapshot))
    }

    private func dismissPictureInPicture() {
        if systemPiP != nil { stopSystemPictureInPicture() }
        lastPlayback = nil
        overlay?.onAspect = nil
        overlay?.onPause = nil
        let panel = pip
        pip = nil
        panel?.detach()
    }

    func toggleFullscreen() {
        guard let hostWindow else { return }
        setFullscreen(!hostWindow.styleMask.contains(.fullScreen))
    }

    func setFullscreen(_ fullscreen: Bool) {
        guard let hostWindow else { return }
        guard fullscreen != hostWindow.styleMask.contains(.fullScreen) else { return }
        theater?.relinquish()
        hostWindow.toggleFullScreen(nil)
    }

    private func closeFromUser() { teardown(notify: true) }

    /// mpv's `fullscreen` starts as "no" and reports it as soon as it is
    /// observed. Obeying that took an already full-screen window out of full
    /// screen on every play, so reports are ignored until mpv echoes the
    /// window's own state back.
    private var awaitingEcho: Bool?

    private func pushFullscreen(_ fullscreen: Bool) {
        awaitingEcho = fullscreen
        mpv?.setProperty("fullscreen", fullscreen ? "yes" : "no")
    }

    private func mpvReportedFullscreen(_ fullscreen: Bool) {
        if let expected = awaitingEcho {
            if fullscreen == expected { awaitingEcho = nil }
            return
        }
        setFullscreen(fullscreen)
    }

    private func teardown(notify: Bool) {
        guard overlay != nil else { return }
        presentedSession = nil
        overlay?.dismissCatalog()
        overlay?.retireDesktop()
        dismissPictureInPicture()
        overlay?.sleepTimer.cancel()
        let handler = onClose
        onClose = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        if EmbeddedPlayerPresenter.shared.overlay === overlay {
            EmbeddedPlayerPresenter.shared.overlay = nil
        }
        overlay = nil
        if hidToolbar { hostWindow?.toolbar?.isVisible = true }
        hidToolbar = false
        mpv?.onFullscreenChanged = nil
        mpv = nil
        awaitingEcho = nil
        if let theater {
            theater.finish()
        } else if let hostWindow, ownedWindow == nil, !wasFullscreen,
           hostWindow.styleMask.contains(.fullScreen) {
            hostWindow.toggleFullScreen(nil)
        }
        ownedWindow?.close()
        ownedWindow = nil
        hostWindow = nil
        if notify { handler?() }
    }

    private func installMonitors(for window: NSWindow) {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consumed = MainActor.assumeIsolated { self?.handleKey(event) ?? false }
            return consumed ? nil : event
        }
        watch(NSWindow.didEnterFullScreenNotification, on: window) { $0.pushFullscreen(true) }
        watch(NSWindow.didExitFullScreenNotification, on: window) { $0.pushFullscreen(false) }
        watch(NSWindow.didMiniaturizeNotification, on: window) { $0.overlay?.dismissCatalog() }
        watch(NSWindow.didResignKeyNotification, on: window) { $0.overlay?.cancelHold() }
        watch(NSWindow.willCloseNotification, on: window) {
            $0.theater?.relinquish()
            $0.closeFromUser()
        }
    }

    private func watch(_ name: Notification.Name, on window: NSWindow,
                       _ action: @escaping @MainActor (EmbeddedPlayerWindowController) -> Void) {
        observers.append(NotificationCenter.default.addObserver(
            forName: name, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { action(self) } }
        })
    }

    /// ⌘W closes the player rather than the app window.
    private func handleKey(_ event: NSEvent) -> Bool {
        guard let hostWindow else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        let letter = event.charactersIgnoringModifiers?.lowercased()
        if event.window?.firstResponder is NSText || event.window?.firstResponder is NSTextField { return false }
        let chord = PlayerShortcuts.chord(for: event)
        let action = chord.flatMap { Settings.shared.playback.playerShortcuts.holder($0)?.action }
        if let pip {
            guard event.window === pip else { return false }
            if event.keyCode == 48 && (flags.isEmpty || flags == .shift) {
                return pip.focusControls(reverse: flags == .shift)
            }
            if flags.isEmpty && event.keyCode == 53 || flags == .command && letter == "w"
                || flags == [.command, .option] && letter == "p" {
                return setPictureInPicture(false)
            }
            if action == .fullscreen {
                _ = setPictureInPicture(false)
                setFullscreen(true)
                return true
            }
            return false
        }
        guard event.window === hostWindow else { return false }
        if overlay?.controlsLocked == true, flags.isEmpty {
            if event.keyCode == 53 { overlay?.unlockControls() }
            return true
        }
        if systemPiP != nil, flags == [.command, .option] && letter == "p" || flags.isEmpty && event.keyCode == 53 {
            return setPictureInPicture(false)
        }
        if flags == [.command, .option] && letter == "p" { return setPictureInPicture(true) }
        // The OSC dispatches configured keys and their display feedback together.
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
            closeFromUser()
            return true
        }
        // Esc goes back unless the player itself entered full screen; then it
        // reaches mpv, which leaves full screen first.
        let playerFullscreen = hostWindow.styleMask.contains(.fullScreen) && !wasFullscreen
        if flags.isEmpty, event.keyCode == 53, overlay?.dismissMenu() == true {
            return true
        }
        if flags.isEmpty, event.keyCode == 53, !playerFullscreen {
            closeFromUser()
            return true
        }
        return false
    }

    /// The window the user is looking at: main, then key, then front-most.
    private static func appWindow() -> NSWindow? {
        // AppKit leaves offscreen windows out of `orderedWindows`.
        if let isolated = IsolatedRun.window { return isolated }
        let candidates: [NSWindow?] = [NSApp.mainWindow, NSApp.keyWindow] + NSApp.orderedWindows
        return candidates.compactMap { $0 }.first { window in
            window.isVisible && window.canBecomeMain && !(window is NSPanel)
                && window.contentView != nil
        }
    }

    private func makeFallbackWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.center()
        ownedWindow = window
        return window
    }
}


/// Shown where the video was while it plays in the system PiP window.
@MainActor
final class PictureInPicturePlaceholder: NSView {
    var onRestore: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        let icon = NSImageView(image: NSImage(systemSymbolName: "pip", accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 44, weight: .light)
        icon.contentTintColor = NSColor(white: 1, alpha: 0.42)
        let label = NSTextField(labelWithString: "Playing in Picture in Picture")
        label.font = .systemFont(ofSize: 15, weight: .medium)
        label.textColor = NSColor(white: 1, alpha: 0.55)
        let stack = NSStackView(views: [icon, label])
        stack.orientation = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([stack.centerXAnchor.constraint(equalTo: centerXAnchor),
                                     stack.centerYAnchor.constraint(equalTo: centerYAnchor)])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Playing in Picture in Picture. Return video to Fastio")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func mouseDown(with event: NSEvent) { if event.clickCount == 2 { onRestore?() } }
    override func accessibilityPerformPress() -> Bool { onRestore?(); return true }
}
