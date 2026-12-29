import AppKit
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// A layer, never an NSView or tracking area. Lua remains the sole owner
/// of hit testing, the timestamp/chapter readout, dragging and release.
@MainActor
final class ScenePreviewLayer {
    let container = CALayer()
    private let surface = CALayer()
    private(set) var image: CGImage?

    init() {
        container.isHidden = true
        container.zPosition = 1
        container.shadowColor = CGColor(gray: 0, alpha: 1)
        container.shadowOpacity = 0.32
        container.shadowRadius = 6
        container.shadowOffset = CGSize(width: 0, height: -2)
        surface.masksToBounds = true
        surface.contentsGravity = .resizeAspect
        surface.backgroundColor = CGColor(gray: 0.05, alpha: 1)
        surface.borderColor = CGColor(gray: 1, alpha: 0.25)
        container.addSublayer(surface)
    }

    /// Convert from the *render* raster, which may be smaller than the
    /// screen backing. Pin the bottom of the fitted picture to the rail.
    nonisolated static func frame(for request: ScenePreviewRequest, imageSize: CGSize,
                                  in bounds: CGRect, flipped: Bool, scale: CGFloat) -> CGRect? {
        guard let p = request.placement, bounds.width > 0, bounds.height > 0,
              imageSize.width > 0, imageSize.height > 0, scale.isFinite, scale > 0 else { return nil }
        let sx = bounds.width / CGFloat(p.canvasWidth), sy = bounds.height / CGFloat(p.canvasHeight)
        let fit = min(CGFloat(request.width) * sx / imageSize.width,
                      CGFloat(request.height) * sy / imageSize.height)
        let w = min(bounds.width, (imageSize.width * fit * scale).rounded() / scale)
        let h = min(bounds.height, (imageSize.height * fit * scale).rounded() / scale)
        guard w > 0, h > 0 else { return nil }
        let center = bounds.minX + (CGFloat(p.x) + CGFloat(request.width) / 2) * sx
        let baseline = CGFloat(p.y + request.height) * sy
        let y = flipped ? bounds.minY + baseline - h : bounds.maxY - baseline
        let x = ((center - w / 2) * scale).rounded() / scale
        return CGRect(x: min(bounds.maxX - w, max(bounds.minX, x)),
                      y: min(bounds.maxY - h, max(bounds.minY, (y * scale).rounded() / scale)),
                      width: w, height: h)
    }

    func update(_ request: ScenePreviewRequest?, image next: CGImage?, in bounds: CGRect,
                flipped: Bool, scale: CGFloat) {
        guard image != nil || next != nil else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let request, let picture = next ?? image,
              let rect = Self.frame(for: request, imageSize: CGSize(width: picture.width, height: picture.height),
                                    in: bounds, flipped: flipped, scale: scale) else {
            container.isHidden = true
            surface.contents = nil
            image = nil
            return
        }
        if image !== picture {
            image = picture
            surface.contents = picture
        }
        if container.bounds.size != rect.size || surface.contentsScale != scale {
            container.bounds = CGRect(origin: .zero, size: rect.size)
            surface.frame = container.bounds
            surface.contentsScale = scale
            surface.borderWidth = 1 / scale
            let radius = min(9, rect.height * 0.08)
            surface.cornerRadius = radius
            container.shadowPath = CGPath(roundedRect: container.bounds, cornerWidth: radius,
                                          cornerHeight: radius, transform: nil)
        }
        // Keep the last valid image during a miss. No layer replacement,
        // implicit animation, or constraint work occurs as the cursor moves.
        let opacity: Float = next == nil ? 0.88 : 1
        if surface.opacity != opacity { surface.opacity = opacity }
        let position = CGPoint(x: rect.midX, y: rect.midY)
        if container.position != position { container.position = position }
        if container.isHidden { container.isHidden = false }
    }
}

/// Native top controls and track menus over the embedded video. The OSC owns
/// title, timeline, lower control groups and seek input; its shared visibility
/// keeps native chrome and cursor presentation synchronized.
final class EmbeddedPlayerOverlay: NSView {
    let playerView: EmbeddedPlayerView
    var onBack: (() -> Void)?
    var title: String

    private let chrome = PassThroughView()
    private let shade = CAGradientLayer()
    private let preview = ScenePreviewLayer()
    private let backButton = NSHostingView(rootView: AnyView(EmptyView()))
    private let fullscreenButton = NSHostingView(rootView: AnyView(EmptyView()))
    let sleepTimer = PlayerSleepTimer()
    private let pipButton = NSHostingView(rootView: AnyView(EmptyView()))
    private let sleepButton = NSHostingView(rootView: AnyView(EmptyView()))
    private let menuModel = PlayerMenuModel()
    private let subtitleFonts: SubtitleFontChoices
    private var catalog: PlayerCatalogPresentation?
    private var catalogHost: NSHostingView<AnyView>?
    private var desktopModel: NuvioPlaybackModel?
    private var desktopHost: PlayerMenuHost?
    private var skipHost: PlayerMenuHost?
    var hasTimedSkipControls: Bool { desktopModel?.skip.available == true }
    private let menuHost = PlayerMenuHost(rootView: AnyView(EmptyView()))
    private var sideConstraints: [NSLayoutConstraint] = []
    private var chromeVisible = false
    private var chromeOpacity: CGFloat = 0
    private var pointerRegion = "outside"
    private var pointerCanvas: CGSize?
    private var lastPointerActivity = -Double.infinity
    private(set) var paused: Bool?
    private var inputAspect: Double?
    private var outputAspect: Double?
    var aspect: Double { outputAspect ?? inputAspect ?? 16.0 / 9 }
    var onAspect: ((CGFloat) -> Void)?
    var onPause: ((Bool) -> Void)?
    private var headerInset: (x: Double, y: Double, right: Double) = (0, 0, 1)

    init(mpv: EmbeddedMPV, title: String) {
        playerView = EmbeddedPlayerView(mpv: mpv)
        subtitleFonts = SubtitleFontChoices(player: mpv, profile: Settings.shared.activeProfileID)
        self.title = title
        super.init(frame: .zero)
        mpv.pointerView = playerView
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor

        playerView.translatesAutoresizingMaskIntoConstraints = false
        chrome.translatesAutoresizingMaskIntoConstraints = false
        addSubview(playerView)
        addSubview(chrome)
        playerView.layer?.addSublayer(preview.container)
        mpv.onScene = { [weak self] request, image in
            guard let self else { return }
            self.preview.update(request, image: image, in: self.playerView.bounds,
                                flipped: self.playerView.isFlipped, scale: self.window?.backingScaleFactor ?? 1)
        }
        mpv.setProperty("user-data/fastio-native-preview", "1")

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

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let window {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification,
                                                      object: window)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(windowVisibilityChanged),
                                                    name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        windowVisibilityChanged()
    }

    override func viewDidHide() {
        super.viewDidHide()
        windowVisibilityChanged()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        windowVisibilityChanged()
    }

    @objc private func windowVisibilityChanged() {
        let visible = !isHiddenOrHasHiddenAncestor && (window?.occlusionState.contains(.visible) == true
            || window is OffscreenPlaybackDestination)
        let player = playerView.mpv
        guard player.sceneVisible != visible else { return }
        player.sceneVisible = visible
        if !visible {
            if pointerRegion == "outside" { player.invalidateHover(.hidden) }
            else { setPointerRegion("outside", reason: .hidden) }
        }
    }

    private func updatePointerCanvas() {
        let canvas = convertToBacking(bounds.size)
        if let pointerCanvas, pointerCanvas != canvas { playerView.mpv.invalidateHover() }
        pointerCanvas = canvas
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updatePointerCanvas()
    }

    override func layout() {
        super.layout()
        updatePointerCanvas()
        let inset: CGFloat = window?.styleMask.contains(.fullScreen) == true ? 32 : 24
        sideConstraints.first?.constant = inset
        sideConstraints.last?.constant = -inset
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shade.frame = chrome.bounds
        CATransaction.commit()
        if let desktopModel { desktopModel.updateSize(bounds.size) }
        else { reportHeaderInset() }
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
        menuHost.rootView = AnyView(PlayerMenuView(model: menuModel).artContext()
            .contextMenu { [menuModel, subtitleFonts] in
                SubtitleFontMenu(menu: menuModel, choices: subtitleFonts)
            })
        subtitleFonts.restore()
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

    var controlsLocked: Bool { desktopModel?.locked == true }
    func unlockControls() {
        if controlsLocked { desktopModel?.press(.lock) }
    }
    func cancelHold() {
        guard desktopModel != nil else { return }
        playerView.mpv.scriptMessage("fastio-desktop-action", "cancel-hold")
    }
    func configureDesktop(identity: PlaybackIdentity, session: UUID) {
        guard desktopHost == nil else { return }
        let model = NuvioPlaybackModel(identity: identity, session: session,
            prefs: Settings.shared.playback.playerInterface, timer: sleepTimer,
            sizing: Settings.shared.playback.videoSizing, player: playerView.mpv)
        model.onClose = { [weak self] in self?.onBack?() }
        let host = PlayerMenuHost(rootView: AnyView(NuvioPlayerControls(model: model).modifier(NuvioLanguageHost())))
        host.translatesAutoresizingMaskIntoConstraints = false
        host.alphaValue = chromeOpacity
        host.accepts = { [weak model, weak self] point in
            guard let self, self.chromeOpacity > 0.02, self.catalog == nil else { return false }
            return model?.hits(point) == true
        }
        desktopHost = host
        desktopModel = model
        chrome.isHidden = true
        addSubview(host, positioned: .below, relativeTo: menuHost)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.topAnchor.constraint(equalTo: topAnchor),
            host.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        model.updateSize(bounds.size)
        attachSkipControl()
    }

    /// The native strip fades independently. Keep this host above the video
    /// even during the ten seconds that the transport controls are hidden.
    func attachSkipControl(in panel: NSView? = nil) {
        guard let model = desktopModel else { return }
        skipHost?.removeFromSuperview()
        let floating = panel != nil
        model.skip.setFloating(floating)
        let parent = panel ?? self
        let host = PlayerMenuHost(rootView: AnyView(NuvioSkipButton(model: model, floating: floating)
            .modifier(NuvioLanguageHost())))
        host.translatesAutoresizingMaskIntoConstraints = false
        host.accepts = { [weak model, weak self] point in
            guard let model, let self, self.catalog == nil, !self.menuModel.isPresented,
                  !model.locked, model.skip.clock.showing else { return false }
            return model.skip.hitArea.contains(point)
        }
        skipHost = host
        if floating { parent.addSubview(host) }
        else { parent.addSubview(host, positioned: .below, relativeTo: menuHost) }
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            host.topAnchor.constraint(equalTo: parent.topAnchor),
            host.bottomAnchor.constraint(equalTo: parent.bottomAnchor)
        ])
    }
    func retireDesktop() {
        desktopModel?.teardown()
        skipHost?.removeFromSuperview()
        skipHost = nil
        desktopHost?.removeFromSuperview()
        desktopHost = nil
        desktopModel = nil
    }

    func openMenu(_ route: PlaybackPanelRoute) {
        if desktopModel?.chaptersShowing == true { desktopModel?.setChapters(false) }
        let wasOpen = catalog?.route.menu == route.menu && catalog?.closing == false
        if wasOpen { catalog?.close(); return }
        dismissCatalog()
        if route.menu == .subtitles || route.menu == .audio {
            let tab: PlayerMenuTab = route.menu == .audio ? .audio : .sub
            revealChrome()
            if menuModel.isPresented, menuModel.tab != .speed {
                if menuModel.tab == tab { menuModel.close() }
                else { menuModel.switchTab(tab) }
                return
            }
            playerView.mpv.scriptMessage("fastio-open-menu", tab.rawValue)
            return
        }
        if menuModel.isPresented { menuModel.close() }
        let presentation = PlayerCatalogPresentation(route)
        let host = NSHostingView(rootView: AnyView(
            PlayerCatalogPanel(model: presentation).modifier(NuvioLanguageHost())
        ))
        catalog = presentation
        catalogHost = host
        host.autoresizingMask = [.width, .height]
        host.frame = bounds
        presentation.remove = { [weak self, weak presentation] in
            guard let self, let presentation, self.catalog === presentation else { return }
            self.catalogHost?.removeFromSuperview()
            self.catalogHost = nil
            self.catalog = nil
            self.window?.makeFirstResponder(self.playerView)
            self.updateCursor()
        }
        addSubview(host, positioned: .above, relativeTo: nil)
        window?.makeFirstResponder(host)
        setPointerRegion("outside")
        NSCursor.setHiddenUntilMouseMoves(false)
    }

    func dismissCatalog() { catalog?.close(immediate: true) }

    /// Esc folds an open menu away before it leaves the player.
    func dismissMenu() -> Bool {
        if let catalog { catalog.back(); return true }
        if desktopModel?.sheetOpen == true {
            playerView.mpv.scriptMessage("fastio-desktop-action", "close-panel")
            return true
        }
        if desktopModel?.chaptersShowing == true {
            desktopModel?.setChapters(false)
            return true
        }
        if desktopModel?.pauseCard == true { desktopModel?.interacted(); return true }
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
        desktopModel?.receive(event)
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
            desktopHost?.alphaValue = chromeOpacity
            desktopHost?.setAccessibilityHidden(chromeOpacity <= 0.01)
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
        guard catalog == nil else { return }
        let point = chrome.convert(event.locationInWindow, from: nil)
        let overHeader = backButton.frame.insetBy(dx: -12, dy: -12).contains(point)
            || pipButton.frame.insetBy(dx: -4, dy: -8).contains(point)
            || sleepButton.frame.insetBy(dx: -4, dy: -8).contains(point)
            || fullscreenButton.frame.insetBy(dx: -12, dy: -12).contains(point)
        let local = convert(event.locationInWindow, from: nil)
        let overButton = desktopModel?.hits(CGPoint(x: local.x, y: isFlipped ? local.y : bounds.height - local.y)) ?? overHeader
        let entered = pointerRegion == "outside"
        setPointerRegion(overButton ? "button" : "inside")
        // The native surface can present at a different raster from AppKit.
        // Use the same conversion for hover, drag and the final button edge.
        playerView.sendMouse(event)
        if let desktopModel {
            desktopModel.pointerActivity(force: entered)
        } else {
            let now = ProcessInfo.processInfo.systemUptime
            if entered || now - lastPointerActivity >= 0.12 {
                lastPointerActivity = now
                revealChrome()
            }
        }
    }

    private func setPointerRegion(_ region: String, reason: SceneInterruption = .leave) {
        guard region != pointerRegion else { return }
        pointerRegion = region
        if region == "outside" { playerView.mpv.invalidateHover(reason) }
        playerView.mpv.setProperty("user-data/fastio-native-hover", region)
    }

    private func revealChrome() {
        if let desktopModel { desktopModel.interacted() }
        else { playerView.mpv.scriptMessage("fastio-activity", "") }
    }

    private func updateCursor() {
        let point = convert(window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
        let hide = catalog == nil && !chromeVisible && chromeOpacity == 0
            && bounds.contains(point) && window?.isKeyWindow == true
        NSCursor.setHiddenUntilMouseMoves(hide)
    }

    override func removeFromSuperview() {
        setPointerRegion("outside")
        NSCursor.setHiddenUntilMouseMoves(false)
        super.removeFromSuperview()
    }
}

/// Attached to the subtitle menu's context menu in both player interfaces.
/// The catalog and the saved selection belong to the playback profile.
@MainActor
private final class SubtitleFontChoices: ObservableObject {
    @Published private(set) var fonts: [ImportedSubtitleFont] = []
    @Published private(set) var selectedID: String?
    @Published private(set) var loading = false
    private weak var player: EmbeddedMPV?
    private let profile: UUID?
    private var operation: Task<Void, Never>?

    init(player: EmbeddedMPV, profile: UUID?) {
        self.player = player
        self.profile = profile
    }

    var current: Bool { profile != nil && profile == Settings.shared.activeProfileID && player != nil }

    private var preference: String? { profile.map { "fastio.player.subtitleFont." + $0.uuidString } }

    func restore() {
        guard current, let profile, let preference else { return }
        let library = SubtitleFontLibrary(profile: profile)
        let saved = UserDefaults.standard.string(forKey: preference)
        loading = true
        operation = Task { [weak self] in
            let fonts = await Task.detached(priority: .utility) { library.available() }.value
            guard let self, !Task.isCancelled, self.current else { return }
            self.fonts = fonts
            self.loading = false
            if let font = ImportedSubtitleFont.matching(saved, among: fonts) { self.select(font) }
        }
    }

    func select(_ font: ImportedSubtitleFont?) {
        guard current, let player, let preference else { return }
        operation?.cancel()
        operation = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let applied = await player.applySubtitleFont(font)
            guard let self, !Task.isCancelled, self.current else { return }
            guard applied else {
                self.reportError("The player couldn’t load this subtitle font.")
                return
            }
            self.selectedID = font?.id
            UserDefaults.standard.set(font?.id, forKey: preference)
        }
    }

    func chooseFile() {
        guard current, let profile else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["ttf", "otf"].compactMap { UTType(filenameExtension: $0) }
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let file = panel.url, current else { return }
        let library = SubtitleFontLibrary(profile: profile)
        operation?.cancel()
        loading = true
        operation = Task { [weak self] in
            let imported = await Task.detached(priority: .userInitiated) { try? library.importFont(file) }.value
            guard let self, !Task.isCancelled, self.current else { return }
            self.loading = false
            guard let imported else {
                self.reportError("Choose a readable TrueType or OpenType font up to 32 MB.")
                return
            }
            self.fonts.removeAll { $0.id == imported.id }
            self.fonts.append(imported)
            self.fonts.sort { $0.displayName < $1.displayName }
            self.select(imported)
        }
    }

    private func reportError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Subtitle font unavailable"
        alert.informativeText = message
        alert.runModal()
    }

    deinit { operation?.cancel() }
}

private struct SubtitleFontMenu: View {
    @ObservedObject var menu: PlayerMenuModel
    @ObservedObject var choices: SubtitleFontChoices

    var body: some View {
        if menu.tab == .sub, choices.current {
            Menu("Subtitle Font") {
                Button { choices.select(nil) } label: {
                    if choices.selectedID == nil { Label("Default", systemImage: "checkmark") }
                    else { Text("Default") }
                }
                ForEach(choices.fonts) { font in
                    Button { choices.select(font) } label: {
                        if choices.selectedID == font.id { Label(font.displayName, systemImage: "checkmark") }
                        else { Text(font.displayName) }
                    }
                }
                Divider()
                Button("Import Font…") { choices.chooseFile() }
            }
            .disabled(choices.loading)
        }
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
