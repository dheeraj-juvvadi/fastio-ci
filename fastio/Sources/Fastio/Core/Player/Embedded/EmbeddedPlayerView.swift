import AppKit
import CoreVideo
import OpenGL.GL3
import QuartzCore

/// Locks a physical trackpad gesture to its dominant axis until the fingers
/// lift, or 180 ms elapse on devices that do not send gesture phases.
struct PlayerTrackpadSwipe {
    enum Axis: String { case horizontal, vertical }
    struct Step: Equatable { let axis: Axis; let count: Int }

    private var axis: Axis?
    private var remainder: CGFloat = 0
    private var previousTime: TimeInterval?

    mutating func step(dx: CGFloat, dy: CGFloat, at time: TimeInterval) -> Step? {
        guard dx != 0 || dy != 0 else { return nil }
        if previousTime.map({ time - $0 >= 0.18 }) ?? true {
            axis = abs(dx) > abs(dy) ? .horizontal : .vertical
            remainder = 0
        }
        previousTime = time
        guard let axis else { return nil }
        let delta = axis == .horizontal ? dx : dy
        if delta * remainder < 0 { remainder = 0 }
        remainder += delta
        let threshold: CGFloat = axis == .horizontal ? 60 : 90
        let count = Int(min(3, max(-3, remainder / threshold)))
        guard count != 0 else { return nil }
        remainder -= CGFloat(count) * threshold
        return Step(axis: axis, count: count)
    }
}

/// AppKit host for libmpv's OpenGL render context. Keys and pointer events are
/// translated into mpv input commands so the Lua OSC keeps working unchanged.
final class EmbeddedPlayerView: NSView {
    let mpv: EmbeddedMPV
    private let renderLayer: EmbeddedGLLayer
    private var waitingForDrawable = true

    init(mpv: EmbeddedMPV) {
        self.mpv = mpv
        renderLayer = EmbeddedGLLayer(mpv: mpv)
        super.init(frame: .zero)
        registerForDraggedTypes([.fileURL])
        wantsLayer = true
        renderLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        mpv.onUpdate = { [weak renderLayer] in renderLayer?.requestFrame() }
        // SwiftUI can install this view after a quick local file has demuxed.
        // The layer owns its CGL context already, so prepare video output now.
        mpv.attach(layer: renderLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// A layer-backed view with our GL layer as its backing layer. Assigning
    /// `layer` after `wantsLayer` left AppKit owning a different layer.
    override func makeBackingLayer() -> CALayer { renderLayer }

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        waitingForDrawable = true
        guard let window else { return }
        window.makeFirstResponder(self)
        updateDrawable()
    }

    override func layout() {
        super.layout()
        updateDrawable()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        waitingForDrawable = true
        updateDrawable()
    }

    /// A new episode can attach before SwiftUI has supplied the final
    /// bounds. Do not spend its initial redraw on a zero-sized backing.
    private func updateDrawable() {
        guard let window else { return }
        if renderLayer.contentsScale != window.backingScaleFactor {
            renderLayer.contentsScale = window.backingScaleFactor
            waitingForDrawable = true
        }
        guard bounds.width > 0, bounds.height > 0 else {
            waitingForDrawable = true
            return
        }
        guard waitingForDrawable else { return }
        waitingForDrawable = false
        renderLayer.requestFrame()
    }

    static func subtitleFile(from pasteboard: NSPasteboard) -> URL? {
        let files = pasteboard.readObjects(forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]) as? [URL]
        guard let files, files.count == 1, let file = files.first,
              ["srt", "vtt", "ass", "ssa"].contains(file.pathExtension.lowercased()),
              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isReadableFile(atPath: file.path) else { return nil }
        return file
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        Self.subtitleFile(from: sender.draggingPasteboard) == nil ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let file = Self.subtitleFile(from: sender.draggingPasteboard) else { return false }
        mpv.command(["sub-add", file.path, "select"])
        return true
    }

    override func keyDown(with event: NSEvent) {
        // ⌘ shortcuts belong to the app, not to mpv.
        if event.modifierFlags.contains(.command) { super.keyDown(with: event); return }
        mpv.keyDown(event)
    }

    override func mouseMoved(with event: NSEvent) { sendMouse(event) }
    override func mouseDragged(with event: NSEvent) { sendMouse(event) }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendMouse(event)
        mpv.mouseButton("MBTN_LEFT", down: true)
    }

    override func mouseUp(with event: NSEvent) {
        sendMouse(event)
        mpv.mouseButton("MBTN_LEFT", down: false)
    }

    override func rightMouseDown(with event: NSEvent) { mpv.mouseButton("MBTN_RIGHT", down: true) }
    override func rightMouseUp(with event: NSEvent) { mpv.mouseButton("MBTN_RIGHT", down: false) }

    private var swipe = PlayerTrackpadSwipe()

    override func scrollWheel(with event: NSEvent) {
        guard event.momentumPhase.isEmpty else { return }
        if event.hasPreciseScrollingDeltas {
            if event.phase == .began { swipe = PlayerTrackpadSwipe() }
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                swipe = PlayerTrackpadSwipe()
                return
            }
            // Physical right/up always means forward/louder, including when
            // macOS reverses the scrolling deltas for natural scrolling.
            let direction: CGFloat = event.isDirectionInvertedFromDevice ? 1 : -1
            guard let step = swipe.step(dx: direction * event.scrollingDeltaX,
                                        dy: -direction * event.scrollingDeltaY,
                                        at: event.timestamp) else { return }
            sendMouse(event)
            if event.modifierFlags.contains(.shift) {
                let delta = step.axis == .horizontal ? event.scrollingDeltaX : event.scrollingDeltaY
                mpv.command(["keypress", delta > 0 ? "Shift+WHEEL_UP" : "Shift+WHEEL_DOWN"])
            } else {
                mpv.scriptMessage("fastio-trackpad-step", "\(step.axis.rawValue) \(step.count)")
            }
            return
        }

        guard event.scrollingDeltaY != 0 else { return }
        sendMouse(event)
        let modifier = event.modifierFlags.contains(.shift) ? "Shift+" : ""
        mpv.command(["keypress", modifier + (event.scrollingDeltaY > 0 ? "WHEEL_UP" : "WHEEL_DOWN")])
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self, userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        sendMouse(event)
        mpv.scriptMessage("fastio-pointer-entered", "")
    }

    override func mouseExited(with event: NSEvent) {
        mpv.scriptMessage("fastio-pointer-left", "")
    }

    /// mpv works in render pixels with the origin at the top left.
    private func sendMouse(_ event: NSEvent) {
        let size = convertToBacking(bounds.size)
        guard size.width > 0, size.height > 0 else { return }
        let point = convertToBacking(convert(event.locationInWindow, from: nil))
        let x = Int(min(size.width - 1, max(0, point.x)))
        let y = Int(min(size.height - 1, max(0, size.height - point.y)))
        mpv.mouseMoved(x: x, y: y)
    }
}

/// A display request can return without CA calling draw. Only that missed
/// request may try once more. A newer request or an actual draw supersedes it.
struct EmbeddedFrameRequests {
    private var queued = false
    private var revision: UInt64 = 0

    mutating func enqueue() -> Bool {
        guard !queued else { return false }
        queued = true
        revision &+= 1
        return true
    }

    mutating func begin() -> UInt64 {
        queued = false
        return revision
    }

    mutating func drew() { revision &+= 1 }
    func missed(_ attempt: UInt64) -> Bool { revision == attempt }

    mutating func takeRetry(_ attempt: UInt64) -> Bool {
        guard missed(attempt) else { return false }
        revision &+= 1
        return true
    }
}

final class EmbeddedGLLayer: CAOpenGLLayer {
    private weak var mpv: EmbeddedMPV?
    /// Created up front so mpv's render context can be made before playback.
    /// Core profile 3.2, as mpv's own macOS output uses; the default layer
    /// format is legacy GL 2.1.
    let ownPixelFormat: CGLPixelFormatObj?
    let ownContext: CGLContextObj?

    init(mpv: EmbeddedMPV) {
        self.mpv = mpv
        let pixelFormat = EmbeddedGLLayer.makePixelFormat()
        ownPixelFormat = pixelFormat
        ownContext = pixelFormat.flatMap(EmbeddedGLLayer.makeContext)
        super.init()
        isAsynchronous = false
        isOpaque = true
        needsDisplayOnBoundsChange = true
    }

    /// Presentation copies never draw, so they own no GL objects.
    override init(layer: Any) {
        mpv = (layer as? EmbeddedGLLayer)?.mpv
        ownPixelFormat = nil
        ownContext = nil
        super.init(layer: layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let ownContext { CGLReleaseContext(ownContext) }
        if let ownPixelFormat { CGLReleasePixelFormat(ownPixelFormat) }
    }

    private static func makePixelFormat() -> CGLPixelFormatObj? {
        let core = CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue)
        let end = CGLPixelFormatAttribute(rawValue: 0)
        let attempts: [[CGLPixelFormatAttribute]] = [
            [kCGLPFAOpenGLProfile, core, kCGLPFAAccelerated, kCGLPFADoubleBuffer,
             kCGLPFAAllowOfflineRenderers, end],
            [kCGLPFAOpenGLProfile, core, kCGLPFADoubleBuffer, end]
        ]
        for attributes in attempts {
            var pixelFormat: CGLPixelFormatObj?
            var count: GLint = 0
            if CGLChoosePixelFormat(attributes, &pixelFormat, &count) == kCGLNoError,
               let pixelFormat { return pixelFormat }
        }
        return nil
    }

    private static func makeContext(_ pixelFormat: CGLPixelFormatObj) -> CGLContextObj? {
        var context: CGLContextObj?
        guard CGLCreateContext(pixelFormat, nil, &context) == kCGLNoError, let context else { return nil }
        var swapInterval: GLint = 1
        CGLSetParameter(context, kCGLCPSwapInterval, &swapInterval)
        return context
    }

    // MARK: Frame pacing

    // Drain Core Animation and VideoToolbox temporaries after each draw,
    // including offscreen PiP frames on this same queue.
    private let displayQueue = DispatchQueue(label: "com.fastio.embedded-gl", qos: .userInteractive,
                                             autoreleaseFrequency: .workItem)
    private let pendingLock = NSLock()
    private var frames = EmbeddedFrameRequests()

    /// Draws as soon as mpv has a frame. `setNeedsDisplay` waits for AppKit,
    /// which does not redraw this backing layer on its own: mpv then logged
    /// "render() not being called" and the picture froze. Requests coalesce,
    /// so a slow draw never builds a queue.
    func requestFrame() {
        guard pendingLock.withLock({ frames.enqueue() }) else { return }
        displayQueue.async { [weak self] in
            guard let self else { return }
            let attempt = self.pendingLock.withLock { self.frames.begin() }
            if let mpv = self.mpv, let ownContext = self.ownContext, mpv.needsPictureInPictureDraw {
                mpv.drawPictureInPicture(cgl: ownContext)
                if mpv.isPictureInPictureActive { return }
            }
            self.display()
            CATransaction.flush()
            guard self.pendingLock.withLock({ self.frames.missed(attempt) }),
                  !self.bounds.isEmpty else { return }
            // A layer in transition may not have had a drawable yet. Give
            // CA one more opportunity without waiting for mpv's frame timeout.
            self.displayQueue.asyncAfter(deadline: .now() + .milliseconds(16)) { [weak self] in
                guard let self, let mpv = self.mpv, mpv.canDraw, !mpv.needsPictureInPictureDraw,
                      !self.bounds.isEmpty, self.pendingLock.withLock({ self.frames.takeRetry(attempt) }) else { return }
                self.display()
                CATransaction.flush()
            }
        }
    }

    override func copyCGLPixelFormat(forDisplayMask mask: UInt32) -> CGLPixelFormatObj {
        guard let ownPixelFormat else { return super.copyCGLPixelFormat(forDisplayMask: mask) }
        _ = CGLRetainPixelFormat(ownPixelFormat)
        return ownPixelFormat
    }

    override func copyCGLContext(forPixelFormat pf: CGLPixelFormatObj) -> CGLContextObj {
        guard let ownContext else { return super.copyCGLContext(forPixelFormat: pf) }
        _ = CGLRetainContext(ownContext)
        return ownContext
    }

    override func canDraw(inCGLContext ctx: CGLContextObj,
                          pixelFormat pf: CGLPixelFormatObj,
                          forLayerTime t: CFTimeInterval,
                          displayTime ts: UnsafePointer<CVTimeStamp>?) -> Bool {
        mpv?.canDraw ?? false
    }

    override func draw(inCGLContext ctx: CGLContextObj,
                       pixelFormat pf: CGLPixelFormatObj,
                       forLayerTime t: CFTimeInterval,
                       displayTime ts: UnsafePointer<CVTimeStamp>?) {
        let scale = contentsScale
        let width = Int(bounds.width * scale)
        let height = Int(bounds.height * scale)
        if width > 0 && height > 0 { pendingLock.withLock { frames.drew() } }
        mpv?.draw(inCGLContext: ctx, width: width, height: height)
        // The default implementation flushes; without it a frame may never show.
        super.draw(inCGLContext: ctx, pixelFormat: pf, forLayerTime: t, displayTime: ts)
    }
}
