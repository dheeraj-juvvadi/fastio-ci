// Nuvio Desktop 0.1.44-beta, GPL-3.0. Adapted by Fastio, 2026-12-21.
// See fastio/Notices/NuvioDesktop. ShelfComponents.kt and ShelfRow.kt.
import AppKit
import QuartzCore
import SwiftUI

/// Pointer input uses window coordinates, so moving the document never feeds
/// its displacement back into the next delta. A stationary press stays a tap.
struct NuvioShelfDrag {
    enum Axis: Equatable { case horizontal, vertical }
    private struct Sample {
        var start, end, delta: Double
    }
    private struct Velocity {
        private var last: Double
        private var direction: FloatingPointSign?
        private var opposite: CGFloat = 0
        private var samples: [Sample] = []
        init(start: TimeInterval) { last = start }

        mutating func add(_ delta: CGFloat, time: TimeInterval) {
            guard delta != 0, delta.isFinite, time >= last else { return }
            let dt = time - last
            if dt >= 0.040 {
                samples.removeAll(keepingCapacity: true)
                last = time
                direction = delta.sign
                opposite = 0
                return
            }
            var accepted = delta
            if let direction, direction != delta.sign {
                opposite += delta
                guard abs(opposite) >= 4 else { return }
                accepted = opposite
                samples.removeAll(keepingCapacity: true)
            }
            opposite = 0
            direction = accepted.sign
            if samples.last?.end == time {
                samples[samples.count - 1].delta += Double(accepted)
            } else if dt > 0 {
                if samples.count == 32 { samples.removeFirst() }
                samples.append(.init(start: last, end: time, delta: Double(accepted)))
            }
            last = time
        }

        /// Fit a quadratic to cumulative position in the last 100 ms, with
        /// the release at zero. Fall back to the window average for a single
        /// sample, an ill-conditioned fit, or a spurious direction reversal.
        func release(time: TimeInterval, scale: CGFloat) -> CGFloat {
            guard time >= last, time - last < 0.040,
                  let first = samples.firstIndex(where: { $0.end >= time - 0.1 }),
                  let end = samples.last?.end else { return 0 }
            let start = samples[first].start
            guard start < end else { return 0 }
            var x = (start - end) * 1000
            var xx = x * x, xxx = x * x * x, xxxx = x * x * x * x
            var position = 0.0, y = 0.0, xy = 0.0, xxy = 0.0
            let window = samples[first...]
            for sample in window {
                position += sample.delta
                let t = (sample.end - end) * 1000
                let t2 = t * t
                x += t
                xx += t2
                xxx += t2 * t
                xxxx += t2 * t2
                y += position
                xy += t * position
                xxy += t2 * position
            }
            let n = Double(window.count + 1)
            let a = xx - x * x / n
            let b = xxx - x * xx / n
            let c = xxxx - xx * xx / n
            let determinant = a * c - b * b
            var velocity = position / (end - start)
            if window.count >= 2, determinant > 0.000001 {
                let slope = ((xy - x * y / n) * c - (xxy - xx * y / n) * b) / determinant
                if slope.isFinite && slope != 0 && slope.sign == velocity.sign { velocity = slope * 1000 }
            }
            let bound = 8000 * scale
            return abs(velocity) >= 50 * scale ? max(-bound, min(bound, velocity)) : 0
        }
    }

    let scale: CGFloat
    private let initial: CGPoint
    private var last: CGPoint
    private var horizontal: Velocity
    private var vertical: Velocity
    private(set) var axis: Axis?

    init(point: CGPoint, time: TimeInterval, scale: CGFloat) {
        self.scale = scale.isFinite && scale > 0 ? scale : 1
        initial = point
        last = point
        horizontal = Velocity(start: time)
        vertical = Velocity(start: time)
    }

    mutating func move(to point: CGPoint, time: TimeInterval) -> CGFloat? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        let dx = last.x - point.x, dy = point.y - last.y
        last = point
        if axis != .vertical { horizontal.add(dx, time: time) }
        if axis != .horizontal { vertical.add(dy, time: time) }
        if let axis { return axis == .horizontal ? dx : dy }
        let x = initial.x - point.x, y = point.y - initial.y
        let slop = 8 * scale
        guard max(abs(x), abs(y)) >= slop else { return nil }
        axis = abs(x) >= abs(y) ? .horizontal : .vertical
        let amount = axis == .horizontal ? x : y
        return amount < 0 ? amount + slop : amount - slop
    }

    func release(time: TimeInterval) -> CGFloat {
        switch axis {
        case .horizontal: horizontal.release(time: time, scale: scale)
        case .vertical: vertical.release(time: time, scale: scale)
        case nil: 0
        }
    }

    static func page(width: CGFloat, leading: CGFloat, trailing: CGFloat, direction: Int) -> CGFloat {
        max(1, width - leading - trailing) * (direction > 0 ? 0.9 : -0.9)
    }

    /// The spline's initial tangent is 1 / 0.35. Match finger velocity and
    /// shorten duration when the remaining document is closer than the coast.
    static func coast(velocity: CGFloat, scale: CGFloat, room: CGFloat) -> (distance: CGFloat, duration: Double)? {
        guard velocity.isFinite, velocity != 0, room > 0, scale > 0 else { return nil }
        let scaledSpeed: Double = 0.35 * Double(abs(velocity))
        let friction: Double = 0.015 * 9.80665 * 39.37 * 160 * 0.84 * Double(scale)
        let exponent: Double = 1 / (log(0.78) / log(0.9) - 1)
        let seconds: Double = pow(scaledSpeed / friction, exponent)
        let length: Double = min(Double(room), seconds * scaledSpeed)
        guard length.isFinite, length >= 0.5 else { return nil }
        let distance: CGFloat = CGFloat(velocity < 0 ? -length : length)
        let duration: Double = length / scaledSpeed
        return (distance: distance, duration: duration)
    }
}

/// Installed on the local clip only. Wheel/trackpad events, secondary clicks
/// and legacy shelves retain native handling. A single AppKit animation owns a
/// coast, without a display link, timer, per-frame state or global event tap.
@MainActor
final class NuvioShelfPan: NSGestureRecognizer {
    var scale: CGFloat = 1
    var reduced = false
    var moving: ((Bool) -> Void)?
    weak var activity: HomeScrollActivity?
    private var drag: NuvioShelfDrag?
    private weak var targetScroll: NSScrollView?
    private let motion = HomeScrollReveal()
    private var caught = false
    private var isMoving = false {
        didSet { if oldValue != isMoving { moving?(isMoving) } }
    }

    init(scale: CGFloat = 1) {
        super.init(target: nil, action: nil)
        self.scale = scale
        delaysPrimaryMouseButtonEvents = true
    }

    required init?(coder: NSCoder) { nil }

    func install(_ scroll: NSScrollView?) {
        guard view !== scroll?.contentView else { return }
        stop()
        if let view { view.removeGestureRecognizer(self) }
        scroll?.contentView.addGestureRecognizer(self)
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        guard !event.modifierFlags.contains(.control) else { state = .failed; return }
        caught = motion.isRunning
        stop()
        drag = NuvioShelfDrag(point: event.locationInWindow, time: event.timestamp, scale: scale)
        if caught { state = .began }
    }

    override func mouseDragged(with event: NSEvent) {
        super.mouseDragged(with: event)
        if drag != nil && !isMoving { activity?.directInput() }
        guard let amount = drag?.move(to: event.locationInWindow, time: event.timestamp),
              let axis = drag?.axis, let shelf = view?.enclosingScrollView else { return }
        if state == .possible { state = .began } else { state = .changed }
        targetScroll = axis == .horizontal ? shelf : shelf.superview?.enclosingScrollView
        guard let scroll = targetScroll else { return }
        if !isMoving {
            activity?.update(.interacting, source: self)
            isMoving = true
        }
        move(scroll, axis: axis, delta: amount)
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        guard let drag, let axis = drag.axis, let scroll = targetScroll else {
            state = caught ? .ended : .failed
            return
        }
        let velocity = drag.release(time: event.timestamp)
        let available = room(scroll, axis: axis, positive: velocity > 0)
        if !reduced, let coast = NuvioShelfDrag.coast(velocity: velocity, scale: scale, room: available) {
            move(scroll, axis: axis, delta: coast.distance, duration: coast.duration,
                 timing: CAMediaTimingFunction(controlPoints: 0.175, 0.5, 0.35, 1))
        } else { stop() }
        state = .ended
    }

    override func reset() {
        super.reset()
        drag = nil
        caught = false
        if !motion.isRunning { stop() }
    }

    @discardableResult
    func page(_ direction: Int, leading: CGFloat, trailing: CGFloat) -> Bool {
        guard let scroll = view?.enclosingScrollView else { return false }
        stop()
        let amount = NuvioShelfDrag.page(width: scroll.contentView.bounds.width, leading: leading,
                                         trailing: trailing, direction: direction)
        targetScroll = scroll
        if reduced { activity?.update(.animating, source: self) }
        move(scroll, axis: .horizontal, delta: amount, duration: reduced ? 0 : 0.24,
             timing: CAMediaTimingFunction(controlPoints: 0.4, 0, 0.2, 1))
        if reduced { stop() }
        return true
    }

    func stop() {
        motion.cancel()
        targetScroll = nil
        isMoving = false
        activity?.update(.idle, source: self)
    }

    private func room(_ scroll: NSScrollView, axis: NuvioShelfDrag.Axis, positive: Bool) -> CGFloat {
        let clip = scroll.contentView
        let area = clip.documentRect
        if axis == .horizontal {
            return max(0, positive ? area.maxX - clip.bounds.maxX : clip.bounds.minX - area.minX)
        }
        return max(0, positive ? area.maxY - clip.bounds.maxY : clip.bounds.minY - area.minY)
    }

    private func move(_ scroll: NSScrollView, axis: NuvioShelfDrag.Axis, delta: CGFloat,
                      duration: Double = 0, timing: CAMediaTimingFunction? = nil) {
        let clip = scroll.contentView
        let amount = axis == .vertical && !clip.isFlipped ? -delta : delta
        let room = room(scroll, axis: axis, positive: amount > 0)
        let adjustment = amount > 0 ? min(room, amount) : max(-room, amount)
        var point = clip.bounds.origin
        if axis == .horizontal { point.x += adjustment } else { point.y += adjustment }
        guard duration > 0, adjustment != 0 else {
            clip.scroll(to: point)
            scroll.reflectScrolledClipView(clip)
            return
        }
        isMoving = true
        motion.move(scroll, to: point, activity: activity, duration: duration, timing: timing) { [weak self] in
            self?.targetScroll = nil
            self?.isMoving = false
        }
        // The coast is now registered separately and can be interrupted
        // from the page or a different shelf.
        activity?.update(.idle, source: self)
    }
}

/// SwiftUI's scroll content can move between native hosts. Resolve on window
/// attachment and remove the recognizer immediately when the row is hidden.
struct NuvioShelfPanAnchor: NSViewRepresentable {
    let pan: NuvioShelfPan
    let scale: CGFloat
    let reduced: Bool

    final class Anchor: NSView {
        var pan: NuvioShelfPan?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attach()
        }
        func attach() {
            guard window != nil, let scroll = enclosingScrollView, !(scroll is HomePageScroll),
                  scroll.contentView.documentRect.height <= scroll.contentSize.height + 1 else {
                pan?.install(nil)
                return
            }
            pan?.install(scroll)
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {
        if view.pan !== pan { view.pan?.install(nil); view.pan = pan }
        pan.activity = context.environment.homeScrollActivity
        pan.scale = scale
        pan.reduced = reduced
        view.attach()
    }
    static func dismantleNSView(_ view: Anchor, coordinator: ()) {
        view.pan?.install(nil)
        view.pan = nil
    }
}

/// ShelfRow.kt uses 40 dp non-focusable arrows over a 94% surface.
struct NuvioShelfArrow: View {
    let next: Bool
    let scale: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: next ? "chevron.forward" : "chevron.backward")
                .font(.system(size: 15 * scale, weight: .medium))
                .foregroundStyle(Theme.ink)
                .frame(width: 40 * scale, height: 40 * scale)
                .background(Theme.surface.opacity(0.94), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain).focusable(false)
        .accessibilityLabel(NuvioText.string(next ? "Next" : "Previous"))
        .padding(next ? .trailing : .leading, 8 * scale)
    }
}
