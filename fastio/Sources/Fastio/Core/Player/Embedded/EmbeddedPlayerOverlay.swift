import AppKit
import QuartzCore
import SwiftUI

/// Native top controls and track menus over the embedded video. The OSC owns
/// title, timeline, lower control groups and seek input; its shared visibility
/// keeps native chrome and cursor presentation synchronized.
final class EmbeddedPlayerOverlay: NSView {
    let playerView: EmbeddedPlayerView
    var onBack: (() -> Void)?
    var title: String

    private let chrome = PassThroughView()
    private let shade = CAGradientLayer()
    private let backButton = NSHostingView(rootView: AnyView(EmptyView()))
    private let fullscreenButton = NSHostingView(rootView: AnyView(EmptyView()))
    let sleepTimer = PlayerSleepTimer()
    private let pipButton = NSHostingView(rootView: AnyView(EmptyView()))
    private let sleepButton = NSHostingView(rootView: AnyView(EmptyView()))
    private let menuModel = PlayerMenuModel()
    private let menuHost = PlayerMenuHost(rootView: AnyView(EmptyView()))
    private var sideConstraints: [NSLayoutConstraint] = []
    private var chromeVisible = false
    private var chromeOpacity: CGFloat = 0
    private var pointerRegion = "outside"
    private(set) var paused: Bool?
    private var inputAspect: Double?
    private var outputAspect: Double?
    var aspect: Double { outputAspect ?? inputAspect ?? 16.0 / 9 }
    var onAspect: ((CGFloat) -> Void)?
    var onPause: ((Bool) -> Void)?
    private var headerInset: (x: Double, y: Double, right: Double) = (0, 0, 1)

    init(mpv: EmbeddedMPV, title: String) {
        playerView = EmbeddedPlayerView(mpv: mpv)
        self.title = title
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor

        playerView.translatesAutoresizingMaskIntoConstraints = false
        chrome.translatesAutoresizingMaskIntoConstraints = false
        addSubview(playerView)
        addSubview(chrome)

        chrome.wantsLayer = true
        chrome.alphaValue = 0
        shade.colors = [NSColor.black.withAlphaComponent(0.6).cgColor, NSColor.clear.cgColor]
        shade.startPoint = CGPoint(x: 0.5, y: 1)
        shade.endPoint = CGPoint(x: 0.5, y: 0)
        chrome.layer?.addSublayer(shade)

        configureButtons()
        chrome.addSubview(backButton)
        chrome.addSubview(fullscreenButton)
        chrome.addSubview(sleepButton)
        chrome.addSubview(pipButton)
        configureMenu(mpv: mpv)

        sideConstraints = [
            backButton.leadingAnchor.constraint(equalTo: chrome.leadingAnchor, constant: 24),
            fullscreenButton.trailingAnchor.constraint(equalTo: chrome.trailingAnchor, constant: -24)
        ]
        NSLayoutConstraint.activate([
            playerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            playerView.trailingAnchor.constraint(equalTo: trailingAnchor),
            playerView.topAnchor.constraint(equalTo: topAnchor),
            playerView.bottomAnchor.constraint(equalTo: bottomAnchor),
            chrome.leadingAnchor.constraint(equalTo: leadingAnchor),
            chrome.trailingAnchor.constraint(equalTo: trailingAnchor),
            chrome.topAnchor.constraint(equalTo: topAnchor),
            chrome.heightAnchor.constraint(equalToConstant: 132),
            backButton.topAnchor.constraint(equalTo: chrome.topAnchor, constant: 26),
            backButton.widthAnchor.constraint(equalToConstant: 40),
            backButton.heightAnchor.constraint(equalToConstant: 40),
            fullscreenButton.centerYAnchor.constraint(equalTo: backButton.centerYAnchor),
            fullscreenButton.widthAnchor.constraint(equalToConstant: 40),
            fullscreenButton.heightAnchor.constraint(equalToConstant: 40),
            pipButton.trailingAnchor.constraint(equalTo: fullscreenButton.leadingAnchor, constant: -8),
            pipButton.centerYAnchor.constraint(equalTo: backButton.centerYAnchor),
            pipButton.widthAnchor.constraint(equalToConstant: 40),
            pipButton.heightAnchor.constraint(equalToConstant: 40),
            sleepButton.trailingAnchor.constraint(equalTo: pipButton.leadingAnchor, constant: -8),
            sleepButton.centerYAnchor.constraint(equalTo: fullscreenButton.centerYAnchor),
            sleepButton.heightAnchor.constraint(equalToConstant: 40)
        ] + sideConstraints)
        let forwardEvent = mpv.onEvent
        mpv.onEvent = { [weak self] event in
            forwardEvent?(event)
            self?.updatePresentation(event)
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(updateReduceMotion),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        updateReduceMotion()
        mpv.requestChromePresentation()
        revealChrome()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func updateReduceMotion() {
        playerView.mpv.setProperty("user-data/fastio-reduce-motion",
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? "1" : "0")
    }

    override var isOpaque: Bool { true }

    override func layout() {
        super.layout()
        let inset: CGFloat = window?.styleMask.contains(.fullScreen) == true ? 32 : 24
        sideConstraints.first?.constant = inset
        sideConstraints.last?.constant = -inset
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shade.frame = chrome.bounds
        CATransaction.commit()
        reportHeaderInset()
    }

    /// The OSC draws the title; tell it where the back button ends and where
    /// its centre sits, as fractions of the view (backing scale and OSD size
    /// then do not matter), so the title sits beside the button.
    private func reportHeaderInset() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let button = chrome.convert(backButton.frame, to: self)
        let x = Double((button.maxX + 16) / bounds.width)
        let midY = isFlipped ? button.midY : bounds.height - button.midY
        let y = Double(midY / bounds.height)
        let right = Double(max(0, sleepButton.frame.minX - 12) / bounds.width)
        guard abs(x - headerInset.x) > 0.0005 || abs(y - headerInset.y) > 0.0005
                || abs(right - headerInset.right) > 0.0005 else { return }
        headerInset = (x, y, right)
        playerView.mpv.setProperty("user-data/fastio-header-inset", String(format: "%.4f,%.4f,%.4f", x, y, right))
    }

    /// The dock's subtitle, audio and speed menus are drawn here, natively,
    /// so they can grow out of their button; the OSC script hands over the
    /// contents (see fastio_osc.lua, "native menu").
    private func configureMenu(mpv: EmbeddedMPV) {
        menuHost.translatesAutoresizingMaskIntoConstraints = false
        menuHost.alphaValue = 0
        menuHost.rootView = AnyView(PlayerMenuView(model: menuModel).artContext())
        menuHost.accepts = { [weak self] _ in self?.menuModel.isPresented ?? false }
        menuModel.setProperty = { [weak mpv] name, value in
            mpv?.scriptMessage("fastio-activity", "")
            mpv?.setProperty(name, value)
        }
        addSubview(menuHost)
        NSLayoutConstraint.activate([
            menuHost.leadingAnchor.constraint(equalTo: leadingAnchor),
            menuHost.trailingAnchor.constraint(equalTo: trailingAnchor),
            menuHost.topAnchor.constraint(equalTo: topAnchor),
            menuHost.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        mpv.setProperty("user-data/fastio-native-menu", "1")
    }

    func configureCaptions(_ captions: PlayerCaptionChoices?) {
        menuModel.captions = captions
        captions?.changed = { [weak menuModel] in menuModel?.objectWillChange.send() }
        captions?.install = { [weak self] file, name, language in
            guard let self, self.menuModel.isPresented else { return }
            self.playerView.mpv.setProperty("sub-visibility", "yes")
            self.playerView.mpv.command(["sub-add", file.path, "cached", name, language])
            self.menuModel.close()
        }
    }

    /// Esc folds an open menu away before it leaves the player.
    func dismissMenu() -> Bool {
        guard menuModel.isPresented else { return false }
        revealChrome()
        menuModel.close()
        return true
    }

    func restoreVideoView() {
        playerView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(playerView, positioned: .below, relativeTo: chrome)
        NSLayoutConstraint.activate([
            playerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            playerView.trailingAnchor.constraint(equalTo: trailingAnchor),
            playerView.topAnchor.constraint(equalTo: topAnchor),
            playerView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        revealChrome()
    }

    private func configureButtons() {
        backButton.translatesAutoresizingMaskIntoConstraints = false
        fullscreenButton.translatesAutoresizingMaskIntoConstraints = false
        pipButton.translatesAutoresizingMaskIntoConstraints = false
        pipButton.rootView = AnyView(
            Droplet(icon: "pip.enter", accessibilityTitle: "Enter Picture in Picture") {
                _ = EmbeddedPlayerWindowController.shared.setPictureInPicture(true)
            }.help("Picture in Picture (⌥⌘P)").artContext().environment(\.darkGlass, true)
        )
        sleepButton.translatesAutoresizingMaskIntoConstraints = false
        sleepButton.rootView = AnyView(PlayerSleepTimerMenu(timer: sleepTimer) { [weak mpv = playerView.mpv] in
            mpv?.setProperty("pause", "yes")
        }.artContext().environment(\.darkGlass, true))
        backButton.rootView = AnyView(
            Droplet(icon: "chevron.left", accessibilityTitle: "Back (Esc)") { [weak self] in
                self?.onBack?()
            }.help("Back (Esc)").artContext().environment(\.darkGlass, true)
        )
        fullscreenButton.rootView = AnyView(
            Droplet(icon: "arrow.up.left.and.arrow.down.right", accessibilityTitle: "Toggle fullscreen (F)") { [weak self] in
                self?.revealChrome()
                EmbeddedPlayerWindowController.shared.toggleFullscreen()
                if let self { self.window?.makeFirstResponder(self.playerView) }
            }.contextMenu {
                VideoSizingMenu { [weak mpv = playerView.mpv] mode in
                    Settings.shared.playback.videoSizing = mode
                    for (name, value) in mode.playerProperties { mpv?.setProperty(name, value) }
                }
            }.help("Toggle fullscreen (F). Control-click for video sizing.").artContext().environment(\.darkGlass, true)
        )
    }

    private func updatePresentation(_ event: EmbeddedMPV.Event) {
        switch event.name {
        case "user-data/fastio-menu":
            menuModel.receive(event.value as? String ?? "")
        case "user-data/fastio-osc-visible":
            guard let visible = event.value as? Bool else { return }
            chromeVisible = visible
            updateCursor()
        case "user-data/fastio-osc-opacity":
            guard let opacity = event.value as? Double, opacity.isFinite else { return }
            chromeOpacity = CGFloat(min(1, max(0, opacity)))
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            chrome.alphaValue = chromeOpacity
            backButton.setAccessibilityHidden(chromeOpacity <= 0.01)
            fullscreenButton.setAccessibilityHidden(chromeOpacity <= 0.01)
            sleepButton.setAccessibilityHidden(chromeOpacity <= 0.01)
            pipButton.setAccessibilityHidden(chromeOpacity <= 0.01)
            menuHost.alphaValue = chromeOpacity
            CATransaction.commit()
            updateCursor()
        case "video-out-params/aspect", "video-params/aspect":
            let ratio = (event.value as? Double).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            if event.name == "video-out-params/aspect" { outputAspect = ratio }
            else { inputAspect = ratio }
            onAspect?(aspect)
        case "pause":
            guard let next = event.value as? Bool else { return }
            if let paused, paused != next {
                // Nothing is drawn over the film: the dock's button shows the
                // change. VoiceOver still hears it.
                NSAccessibility.post(element: self, notification: .announcementRequested, userInfo: [
                    .announcement: next ? "Paused" : "Playing",
                    .priority: NSAccessibilityPriorityLevel.medium.rawValue])
            }
            paused = next
            onPause?(next)
        default:
            break
        }
    }

    // MARK: OSC chrome

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        forwardPointer(event)
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        forwardPointer(event)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        setPointerRegion("outside")
        NSCursor.setHiddenUntilMouseMoves(false)
    }

    private func forwardPointer(_ event: NSEvent) {
        let point = chrome.convert(event.locationInWindow, from: nil)
        let overButton = backButton.frame.insetBy(dx: -12, dy: -12).contains(point)
            || pipButton.frame.insetBy(dx: -4, dy: -8).contains(point)
            || sleepButton.frame.insetBy(dx: -4, dy: -8).contains(point)
            || fullscreenButton.frame.insetBy(dx: -12, dy: -12).contains(point)
        setPointerRegion(overButton ? "button" : "inside")
        let size = playerView.convertToBacking(playerView.bounds.size)
        guard size.width > 0, size.height > 0 else { return }
        let position = playerView.convertToBacking(playerView.convert(event.locationInWindow, from: nil))
        playerView.mpv.mouseMoved(
            x: Int(min(size.width - 1, max(0, position.x))),
            y: Int(min(size.height - 1, max(0, size.height - position.y))))
        revealChrome()
    }

    private func setPointerRegion(_ region: String) {
        guard region != pointerRegion else { return }
        pointerRegion = region
        playerView.mpv.setProperty("user-data/fastio-native-hover", region)
    }

    private func revealChrome() {
        playerView.mpv.scriptMessage("fastio-activity", "")
    }

    private func updateCursor() {
        let point = convert(window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
        let hide = !chromeVisible && chromeOpacity == 0
            && bounds.contains(point) && window?.isKeyWindow == true
        NSCursor.setHiddenUntilMouseMoves(hide)
    }

    override func removeFromSuperview() {
        setPointerRegion("outside")
        NSCursor.setHiddenUntilMouseMoves(false)
        super.removeFromSuperview()
    }
}

/// Lets clicks fall through to the video except on its own controls.
private final class PassThroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard alphaValue > 0.01 else { return nil }
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}
