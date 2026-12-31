import AppKit
import Combine
import SwiftUI

enum PreheatPreferences {
    static let debugKey = "fastio.preheat.debug"
    static let debugByDefault = false
}

/// Exists only while the diagnostics switch is on. Redraw only on a change
/// of target geometry or statistics, never for a raw mouse coordinate.
@MainActor
final class PreheatDebugOverlay: NSView {
    private(set) var targetRect: CGRect?
    private var stats = PreheatStats()
    var acceptedWarmups = 0 {
        didSet { if oldValue != acceptedWarmups { needsDisplay = true } }
    }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var readout: String {
        let count = stats.hits + stats.misses
        let hits = count == 0 ? "—" : "\(stats.hits)/\(count) " + String(format: "(%.1f%%)", stats.accuracy * 100)
        let lead = stats.hits == 0 ? "" : String(format: " · %.0f ms lead", stats.averageLeadMs)
        return "Pointer hits \(hits)\(lead)  ·  Stream warmups accepted \(acceptedWarmups)"
    }

    func show(_ windowRect: CGRect?, stats: PreheatStats) {
        let local = windowRect.map { convert($0, from: nil) }
        guard local != targetRect || self.stats != stats else { return }
        targetRect = local
        self.stats = stats
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if let rect = targetRect {
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 1.5, dy: 1.5), xRadius: 10, yRadius: 10)
            NSColor.systemGreen.setStroke()
            path.lineWidth = 2.5
            path.stroke()
        }
        let title = readout as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let size = title.size(withAttributes: attributes)
        let box = NSRect(x: bounds.maxX - ceil(size.width) - 42, y: bounds.maxY - 48,
                         width: ceil(size.width) + 26, height: 32)
        NSColor.black.withAlphaComponent(0.82).setFill()
        NSBezierPath(roundedRect: box, xRadius: 10, yRadius: 10).fill()
        title.draw(at: NSPoint(x: box.minX + 13, y: box.midY - ceil(size.height / 2)), withAttributes: attributes)
    }
}

extension EnvironmentValues {
    @Entry var preheatCoordinator: PreheatCoordinator? = nil
}

extension View {
    /// Apply to a real control's hit area. Playback intents require a scoped
    /// media item and must never be inferred from labels or screen position.
    func preheatTarget(id: String, destination: PreheatDestination) -> some View {
        background {
            PreheatAnchor(id: id, destination: destination)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    func preheatStreamButton(_ button: StreamButtonPreheat?) -> some View {
        background {
            if let button {
                PreheatAnchor(id: button.id, destination: .playback(button.intent))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct PreheatAnchor: NSViewRepresentable {
    let id: String
    let destination: PreheatDestination
    @Environment(\.preheatCoordinator) private var coordinator
    @Environment(\.screenIsActive) private var active
    @Environment(\.isEnabled) private var enabled

    func makeNSView(context: Context) -> Anchor { Anchor(frame: .zero) }
    func updateNSView(_ view: Anchor, context: Context) {
        view.configure(active && enabled ? coordinator : nil, id: id, destination: destination)
    }
    static func dismantleNSView(_ view: Anchor, coordinator: ()) { view.coordinator?.remove(view) }

    final class Anchor: NSView, PreheatTargetSource {
        weak var coordinator: PreheatCoordinator?
        private var id = ""
        private var destination: PreheatDestination?
        var isStreamButton: Bool { destination?.streamIntent != nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func configure(_ next: PreheatCoordinator?, id: String, destination: PreheatDestination) {
            if coordinator !== next || self.id != id {
                coordinator?.remove(self)
                coordinator = next
                self.id = id
                next?.preheatTarget(self)
            }
            self.destination = destination
        }

        func appendPreheatTargets(to targets: inout [PreheatTarget]) {
            guard !isHiddenOrHasHiddenAncestor, !visibleRect.isEmpty else { return }
            targets.append(PreheatTarget(id: id, rect: convert(visibleRect, to: nil)))
        }

        func preheatDestination(for id: String) -> PreheatDestination? {
            self.id == id ? destination : nil
        }
    }
}

/// The Desktop sidebar has four centered 56 dp slots. In auto-expanding mode
/// only register the part common to the collapsed and expanded hit areas.
struct PreheatSidebar: View {
    let metrics: NuvioNavigationMetrics

    var body: some View {
        if !metrics.top {
            VStack(spacing: 0) {
                ForEach(NuvioNavigationMetrics.tabs) { tab in
                    Color.clear
                        .frame(width: metrics.leading - 12 * metrics.scale, height: 48 * metrics.scale)
                        .preheatTarget(id: "tab/" + tab.rawValue, destination: .navigation(tab))
                        .frame(width: metrics.leading, height: 56 * metrics.scale)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// Desktop Sources is a modal over a retained Details page. Only the active
/// manual picker can opt in, and even then only its stream buttons participate.
struct PreheatSourcePickerKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        let next = nextValue()
        value = value || next
    }
}

enum PreheatTrackingMode {
    case disabled, browse, streams

    init(enabled: Bool, context: NuvioControllerContext, sourcePicker: Bool) {
        guard enabled, context.intersection([.pin, .profile]).isEmpty else { self = .disabled; return }
        if sourcePicker { self = .streams }
        else { self = context.contains(.modal) ? .disabled : .browse }
    }
}

/// The environment carries only the window's stable coordinator. No pointer
/// position or changing probability is published into the SwiftUI view tree.
@MainActor
struct PreheatShell: ViewModifier {
    let tab: AppTab
    let enabled: Bool
    let desktopScale: CGFloat?
    @StateObject private var coordinator = PreheatCoordinator()
    @State private var context: NuvioControllerContext = []
    @State private var sourcePicker = false
    @AppStorage(PreheatPreferences.debugKey) private var debug = PreheatPreferences.debugByDefault

    func body(content: Content) -> some View {
        content
            .environment(\.preheatCoordinator, coordinator)
            .onPreferenceChange(NuvioControllerContextKey.self) { context = $0.intersection([.modal, .pin, .profile]) }
            .onPreferenceChange(PreheatSourcePickerKey.self) { sourcePicker = $0 }
            .onChange(of: tab) { _, _ in coordinator.reset() }
            .overlay {
                PreheatWindow(model: coordinator, mode: .init(enabled: enabled, context: context, sourcePicker: sourcePicker),
                              desktopScale: desktopScale, debug: debug)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

private struct PreheatWindow: NSViewRepresentable {
    let model: PreheatCoordinator
    let mode: PreheatTrackingMode
    let desktopScale: CGFloat?
    let debug: Bool

    func makeNSView(context: Context) -> PreheatTrackingView { PreheatTrackingView(frame: .zero) }
    func updateNSView(_ view: PreheatTrackingView, context: Context) {
        model.streamsOnly = mode == .streams
        view.configure(model, enabled: mode != .disabled, desktopScale: desktopScale, debug: debug)
    }
    static func dismantleNSView(_ view: PreheatTrackingView, coordinator: ()) { view.disconnect() }
}

/// Only local events in this key window are observed. Nothing is intercepted,
/// posted, polled or written to disk. Tracking areas also request mouseMoved
/// delivery without changing NSWindow.acceptsMouseMovedEvents for other views.
@MainActor
final class PreheatTrackingView: NSView {
    private weak var model: PreheatCoordinator?
    private var monitor: Any?
    private var area: NSTrackingArea?
    private var scopeChanges: AnyCancellable?
    private var warmups: AnyCancellable?
    private var enabled = false
    private var desktopScale: CGFloat?
    private(set) var hud: PreheatDebugOverlay?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(_ next: PreheatCoordinator, enabled: Bool, desktopScale: CGFloat?, debug: Bool) {
        if model !== next { disconnect(); model = next }
        self.desktopScale = desktopScale
        if self.enabled && !enabled { model?.reset() }
        self.enabled = enabled
        if debug && hud == nil {
            let view = PreheatDebugOverlay(frame: bounds)
            view.autoresizingMask = [.width, .height]
            view.setAccessibilityElement(false)
            addSubview(view)
            hud = view
            model?.overlay = view
            view.show(nil, stats: next.stats)
        } else if !debug && hud != nil {
            warmups = nil
            model?.overlay = nil
            hud?.removeFromSuperview()
            hud = nil
        }
        install()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window !== newWindow { uninstall() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        install()
    }

    private func install() {
        guard model != nil, let window, !ArtworkVisibility.shared.offscreenHost else { return }
        if let hud, warmups == nil {
            warmups = PlaybackWarmSlot.observeAdmissions { [weak hud] in hud?.acceptedWarmups += 1 }
        }
        guard monitor == nil else { return }
        let tracking = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited,
            .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(tracking)
        area = tracking
        let center = NotificationCenter.default
        for name in [NSWindow.didResignKeyNotification, NSWindow.willBeginSheetNotification,
                     NSWindow.willStartLiveResizeNotification, NSWindow.willCloseNotification] {
            center.addObserver(self, selector: #selector(interrupted), name: name, object: window)
        }
        scopeChanges = PlaybackSourceAttempt.Scope.observeChanges { [weak self] in
            self?.model?.reset(endingSession: true)
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .leftMouseDragged,
            .rightMouseDown, .otherMouseDown, .scrollWheel, .beginGesture, .endGesture, .swipe, .magnify,
            .rotate, .smartMagnify, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.receive(event) }
            return event
        }
    }

    private func uninstall() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let area { removeTrackingArea(area) }
        area = nil
        scopeChanges = nil
        warmups = nil
        NotificationCenter.default.removeObserver(self)
        model?.reset(endingSession: true)
    }

    func disconnect() {
        uninstall()
        model?.overlay = nil
        hud?.removeFromSuperview()
        hud = nil
        model = nil
    }

    @objc private func interrupted() { model?.reset() }
    override func mouseExited(with event: NSEvent) { model?.reset() }

    private func receive(_ event: NSEvent) {
        guard let model, let window, event.window === window else { return }
        switch event.type {
        case .beginGesture, .endGesture, .swipe, .magnify, .rotate, .smartMagnify:
            model.scroll(at: event.timestamp)
        case .mouseMoved, .leftMouseDown, .scrollWheel:
            guard enabled, window.isKeyWindow, window.attachedSheet == nil,
                  !ArtworkVisibility.shared.suspended, !event.modifierFlags.contains(.control),
                  bounds.contains(convert(event.locationInWindow, from: nil)) else {
                if event.type == .scrollWheel { model.scroll(at: event.timestamp) }
                else { model.reset() }
                return
            }
            if event.type == .leftMouseDown {
                model.click(at: event.locationInWindow, time: event.timestamp, in: window)
            } else {
                let viewport = PreheatViewport(size: bounds.size, scale: window.backingScaleFactor,
                                               desktopScale: desktopScale)
                if event.type == .scrollWheel {
                    let ended = (event.phase.isEmpty || event.phase.contains(.ended)) &&
                        (event.momentumPhase.isEmpty || event.momentumPhase.contains(.ended))
                    model.scroll(at: event.timestamp, resting: ended ? (event.locationInWindow, window, viewport) : nil)
                } else {
                    model.move(to: event.locationInWindow, at: event.timestamp, in: window, viewport: viewport)
                }
            }
        default:
            model.reset()
        }
    }
}
