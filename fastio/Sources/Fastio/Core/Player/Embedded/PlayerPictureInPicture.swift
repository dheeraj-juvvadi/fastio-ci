import AppKit

enum PictureInPicturePlacement {
    static func frame(in visible: NSRect, aspect input: CGFloat, previous: NSRect? = nil) -> NSRect {
        let ratio = input.isFinite && input > 0 ? input : 16.0 / 9
        let inset = min(24, min(visible.width, visible.height) / 12)
        let available = visible.insetBy(dx: inset, dy: inset)
        let width = min(max(previous?.width ?? 480, 320, 180 * ratio),
                        available.width, available.height * ratio)
        let size = NSSize(width: width, height: width / ratio)
        let x = min(max((previous?.maxX ?? available.maxX) - width, available.minX), available.maxX - width)
        let y = min(max(previous.map { $0.maxY - size.height } ?? available.minY, available.minY),
                    available.maxY - size.height)
        return NSRect(origin: CGPoint(x: x, y: y), size: size)
    }
}

/// A native floating presentation of the existing render view. This class
/// cannot load media or create a second mpv context.
@MainActor
final class PlayerPictureInPicture: NSPanel, NSWindowDelegate {
    private let video: EmbeddedPlayerView
    private let controls: PictureInPictureControls
    private let isolated: Bool
    private var ratio: CGFloat
    private weak var sourceWindow: NSWindow?
    var restore: (() -> Void)?

    init(video: EmbeddedPlayerView, source: NSWindow, title: String, aspect: CGFloat, paused: Bool) {
        self.video = video
        sourceWindow = source
        isolated = IsolatedRun.isActive
        ratio = aspect
        controls = PictureInPictureControls(frame: .zero)
        let visible = source.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? source.frame
        var frame = PictureInPicturePlacement.frame(in: visible, aspect: aspect)
        if isolated { frame.origin = CGPoint(x: -30_000, y: -30_000) }
        super.init(contentRect: frame, styleMask: [.borderless, .resizable],
                   backing: .buffered, defer: false)
        self.title = title
        setAccessibilityTitle("\(title) — Picture in Picture")
        isReleasedWhenClosed = false
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        backgroundColor = .black
        hasShadow = true
        acceptsMouseMovedEvents = true
        appearance = NSAppearance(named: .darkAqua)
        delegate = self
        let container = NSView(frame: NSRect(origin: .zero, size: frame.size))
        contentView = container
        video.removeFromSuperview()
        video.translatesAutoresizingMaskIntoConstraints = true
        video.autoresizingMask = [.width, .height]
        video.frame = container.bounds
        container.addSubview(video)
        controls.frame = container.bounds
        controls.autoresizingMask = [.width, .height]
        controls.togglePlayback = { [weak video] in video?.mpv.command(["keypress", "SPACE"]) }
        controls.restore = { [weak self] in self?.restore?() }
        controls.setPaused(paused)
        container.addSubview(controls)
        updateRatio(aspect, force: true)
        NotificationCenter.default.addObserver(self, selector: #selector(displaysChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    override var canBecomeKey: Bool { !isolated }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        isolated ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }

    func showPanel() {
        if isolated { orderBack(nil) } else { makeKeyAndOrderFront(nil) }
        makeFirstResponder(video)
    }

    func setPaused(_ paused: Bool) { controls.setPaused(paused) }

    func focusControls(reverse: Bool) -> Bool {
        guard firstResponder === video else { return false }
        return controls.focusFirst(reverse: reverse)
    }

    func updateRatio(_ aspect: CGFloat, force: Bool = false) {
        guard aspect.isFinite, aspect > 0, force || abs(aspect - ratio) > 0.001 else { return }
        ratio = aspect
        contentAspectRatio = NSSize(width: aspect, height: 1)
        guard let visible = (screen ?? sourceWindow?.screen ?? NSScreen.main)?.visibleFrame else { return }
        let minWidth = min(max(320, 180 * aspect), visible.width, visible.height * aspect)
        contentMinSize = NSSize(width: minWidth, height: minWidth / aspect)
        if !isolated {
            let adjusted = PictureInPicturePlacement.frame(in: visible, aspect: aspect, previous: frame)
            if adjusted != frame { setFrame(adjusted, display: true) }
        }
    }

    @objc private func displaysChanged() { updateRatio(ratio, force: true) }
    func windowDidChangeScreen(_ notification: Notification) { displaysChanged() }
    func windowDidBecomeKey(_ notification: Notification) { makeFirstResponder(video) }
    func windowShouldClose(_ sender: NSWindow) -> Bool { restore?(); return false }

    func detach() {
        NotificationCenter.default.removeObserver(self)
        restore = nil
        delegate = nil
        controls.cancelHide()
        orderOut(nil)
        video.removeFromSuperview()
        contentView = nil
        close()
    }
}

@MainActor
private final class PictureInPictureControls: NSView {
    var restore: (() -> Void)?
    var togglePlayback: (() -> Void)?
    private let material = NSVisualEffectView()
    private let play = NSButton()
    private let back = NSButton()
    private var hide: Timer?

    override init(frame: NSRect) {
        super.init(frame: frame)
        material.material = .hudWindow
        material.blendingMode = .withinWindow
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = 15
        material.layer?.masksToBounds = true
        material.translatesAutoresizingMaskIntoConstraints = false
        addSubview(material)
        let controls = NSStackView(views: [play, back])
        controls.spacing = 2
        controls.translatesAutoresizingMaskIntoConstraints = false
        material.addSubview(controls)
        for button in [play, back] {
            button.isBordered = false
            button.bezelStyle = .accessoryBarAction
            button.imagePosition = .imageOnly
            button.target = self
            button.contentTintColor = .white
            button.widthAnchor.constraint(equalToConstant: 36).isActive = true
            button.heightAnchor.constraint(equalToConstant: 30).isActive = true
        }
        back.image = NSImage(systemSymbolName: "pip.exit", accessibilityDescription: nil)
        back.setAccessibilityLabel("Return to Fastio")
        back.toolTip = "Return to Fastio (Esc)"
        back.action = #selector(returnToPlayer)
        play.action = #selector(playPause)
        NSLayoutConstraint.activate([
            material.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            material.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            controls.leadingAnchor.constraint(equalTo: material.leadingAnchor, constant: 4),
            controls.trailingAnchor.constraint(equalTo: material.trailingAnchor, constant: -4),
            controls.topAnchor.constraint(equalTo: material.topAnchor),
            controls.bottomAnchor.constraint(equalTo: material.bottomAnchor)
        ])
        activity()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    func setPaused(_ paused: Bool) {
        let label = paused ? "Play" : "Pause"
        play.image = NSImage(systemSymbolName: paused ? "play.fill" : "pause.fill", accessibilityDescription: nil)
        play.toolTip = label
        play.setAccessibilityLabel(label)
    }

    func focusFirst(reverse: Bool) -> Bool {
        activity()
        return window?.makeFirstResponder(reverse ? back : play) == true
    }

    @objc private func returnToPlayer() { restore?() }
    @objc private func playPause() { togglePlayback?(); activity() }
    func cancelHide() { hide?.invalidate(); hide = nil }

    private func activity() {
        cancelHide()
        material.isHidden = false
        hide = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !NSWorkspace.shared.isVoiceOverEnabled else { return }
                if let focused = self.window?.firstResponder as? NSView, focused.isDescendant(of: self.material) { return }
                self.material.isHidden = true
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.activeAlways, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited],
                                       owner: self, userInfo: nil))
    }
    override func mouseMoved(with event: NSEvent) { activity() }
    override func mouseEntered(with event: NSEvent) { activity() }
    override func mouseDown(with event: NSEvent) {
        activity()
        if event.clickCount == 2 { restore?() }
        else { window?.performDrag(with: event) }
    }
}
