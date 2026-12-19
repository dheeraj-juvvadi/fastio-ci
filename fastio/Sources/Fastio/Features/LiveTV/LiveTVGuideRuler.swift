import AppKit
import SwiftUI

/// One fixed-height ruler sharing the channel list's time axis. Only the
/// three real controls participate in hit testing and keyboard navigation.
struct LiveTVGuideRuler: NSViewRepresentable {
    let interval: LiveTVGuideWindow
    let now: Date
    let column: CGFloat
    let nowX: CGFloat?
    let accent: NSColor
    @Binding var shift: Int

    func makeNSView(context: Context) -> Ruler { Ruler(frame: .zero) }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Ruler, context: Context) -> CGSize? {
        // The guide owns the width. Neither the buttons nor the time labels
        // participate in fitting the ruler to the surrounding window.
        let width = proposal.width ?? 0
        return CGSize(width: width.isFinite ? max(0, width) : 0, height: LiveTVGuideViewport.rulerHeight + 1)
    }

    func updateNSView(_ view: Ruler, context: Context) {
        view.update(self, enabled: context.environment.isEnabled,
                    rtl: context.environment.layoutDirection == .rightToLeft)
    }

    static func dismantleNSView(_ view: Ruler, coordinator: ()) { view.binding = nil }

    final class Ruler: NSView {
        private static let regular = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        private static let bold = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
        private static let muted = NSColor(Theme.ink3)
        private static let divider = NSColor(Theme.ink).withAlphaComponent(0.08)
        private static let height = LiveTVGuideViewport.rulerHeight

        private struct Label {
            let date: Date
            let text: NSString
            let size: CGSize

            init(_ date: Date, font: NSFont) {
                self.date = date
                let label = liveTVTime(date) as NSString
                text = label
                size = label.size(withAttributes: [.font: font])
            }
        }

        private let earlier = Control(step: -1, label: NSLocalizedString("Earlier", comment: "Live TV guide navigation"))
        private let later = Control(step: 1, label: NSLocalizedString("Later", comment: "Live TV guide navigation"))
        private var back: Control?
        private var interval: LiveTVGuideWindow?
        private var ticks: [Label] = []
        private var clock: Label?
        private var nowX: CGFloat?
        private var column: CGFloat = 0
        private var accent: NSColor?
        private var locale = Locale.current
        private var zone = TimeZone.current
        fileprivate var binding: Binding<Int>?
        fileprivate var rtl = false
        override var isFlipped: Bool { true }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            clipsToBounds = true
            setAccessibilityElement(true)
            setAccessibilityRole(.group)
            addSubview(earlier)
            addSubview(later)
        }

        required init?(coder: NSCoder) { return nil }

        func update(_ values: LiveTVGuideRuler, enabled: Bool, rtl: Bool) {
            binding = values.$shift
            let shift = values.shift
            let range = LiveTVGuideWindow.shifts
            let controlsChanged = column != values.column || self.rtl != rtl || (back != nil) != (shift != 0)
            let formatChanged = locale != .current || zone != .current
            let intervalChanged = interval != values.interval || formatChanged
            let clockChanged = clock?.date != (values.nowX == nil ? nil : values.now) || formatChanged
            if intervalChanged {
                locale = .current
                zone = .current
                interval = values.interval
                ticks = values.interval.ticks.map { Label($0, font: Self.regular) }
                if let first = ticks.first {
                    setAccessibilityLabel("Guide from \(first.text) to \(liveTVTime(values.interval.end))")
                }
            }
            if clockChanged {
                clock = values.nowX == nil ? nil : Label(values.now, font: Self.bold)
            }
            if intervalChanged || clockChanged || column != values.column || nowX != values.nowX || accent != values.accent {
                column = values.column
                nowX = values.nowX
                accent = values.accent
                needsDisplay = true
            }
            earlier.enable(enabled && shift > range.lowerBound)
            later.enable(enabled && shift < range.upperBound)
            if controlsChanged {
                self.rtl = rtl
                if shift != 0, back == nil {
                    let button = Control(step: 0, label: NSLocalizedString("Back to now", comment: "Live TV guide navigation"))
                    addSubview(button, positioned: .below, relativeTo: later)
                    back = button
                } else if shift == 0, let back {
                    if window?.firstResponder === back { window?.makeFirstResponder(earlier) }
                    back.removeFromSuperview()
                    self.back = nil
                }
                // The channel column and time axis stay aligned with the
                // native list. Mirror the controls inside that column.
                var start: CGFloat = 0
                for button in [earlier, back, later].compactMap({ $0 }) {
                    let width = button.labelSize.map { ceil($0.width) + 12 } ?? 24
                    let x = rtl ? column - start - width : start
                    button.frame = CGRect(x: x, y: 4, width: width, height: 24)
                    button.needsDisplay = true
                    start += width + 2
                }
            }
            back?.enable(enabled)
        }

        fileprivate func activate(_ step: Int) -> Bool {
            guard let binding else { return false }
            let current = binding.wrappedValue
            let next = step == 0 ? 0 : current + step
            guard next != current, LiveTVGuideWindow.shifts.contains(next) else { return false }
            binding.wrappedValue = next
            return true
        }

        override func draw(_ dirtyRect: NSRect) {
            Self.divider.setFill()
            CGRect(x: 0, y: Self.height, width: bounds.width, height: 1).fill()
            let width = bounds.width - column
            guard let interval, width > 0 else { return }
            var layout = LiveTVRulerLayout(width: width, nowX: nowX, nowWidth: clock?.size.width ?? 0)
            func paint(_ label: Label, x: CGFloat, font: NSFont, ink: NSColor) {
                let origin = CGPoint(x: column + x, y: ((Self.height - label.size.height) / 2).rounded())
                label.text.draw(at: origin, withAttributes: [.font: font, .foregroundColor: ink])
            }
            for tick in ticks {
                let x = interval.x(tick.date, width: width)
                if layout.placeTick(at: x, labelWidth: tick.size.width) {
                    paint(tick, x: x, font: Self.regular, ink: Self.muted)
                }
            }
            if let x = layout.now?.lowerBound, let clock, let accent {
                paint(clock, x: x, font: Self.bold, ink: accent)
            }
        }
    }

    private final class Control: NSView {
        private static let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
        private static let normal = NSColor(Theme.ink2)
        private static let disabled = NSColor(Theme.ink3).withAlphaComponent(0.5)
        private let step: Int
        private let label: NSString?
        let labelSize: CGSize?
        private var enabled = true
        private var pressed = false
        private var ruler: Ruler? { superview as? Ruler }
        override var acceptsFirstResponder: Bool { enabled }
        override var isFlipped: Bool { true }
        override var focusRingMaskBounds: NSRect { bounds }
        override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill() }

        init(step: Int, label: String) {
            self.step = step
            let text = step == 0 ? NSLocalizedString("Now", comment: "Live TV guide navigation") as NSString : nil
            self.label = text
            labelSize = text?.size(withAttributes: [.font: Control.font])
            super.init(frame: .zero)
            focusRingType = .exterior
            setAccessibilityElement(true)
            setAccessibilityRole(.button)
            setAccessibilityLabel(label)
            setAccessibilityEnabled(true)
        }

        required init?(coder: NSCoder) { return nil }

        func enable(_ value: Bool) {
            guard value != enabled else { return }
            enabled = value
            pressed = false
            setAccessibilityEnabled(value)
            needsDisplay = true
        }

        override func draw(_ dirtyRect: NSRect) {
            let color = !enabled ? Self.disabled : pressed ? Self.normal.withAlphaComponent(0.6) : Self.normal
            if let label, let labelSize {
                label.draw(at: CGPoint(x: (bounds.width - labelSize.width) / 2,
                                       y: ((bounds.height - labelSize.height) / 2).rounded()),
                           withAttributes: [.font: Self.font, .foregroundColor: color])
            } else {
                let direction: CGFloat = (step < 0) != (ruler?.rtl == true) ? -1 : 1
                let path = NSBezierPath()
                path.move(to: CGPoint(x: bounds.midX - 2 * direction, y: bounds.midY - 4))
                path.line(to: CGPoint(x: bounds.midX + 2 * direction, y: bounds.midY))
                path.line(to: CGPoint(x: bounds.midX - 2 * direction, y: bounds.midY + 4))
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                path.lineWidth = 1.5
                color.setStroke()
                path.stroke()
            }
        }

        override func mouseDown(with event: NSEvent) { pressed = enabled; needsDisplay = true }
        override func mouseUp(with event: NSEvent) {
            let activate = pressed && bounds.contains(convert(event.locationInWindow, from: nil))
            pressed = false
            needsDisplay = true
            if activate { _ = accessibilityPerformPress() }
        }

        override func accessibilityPerformPress() -> Bool { enabled && ruler?.activate(step) == true }

        override func keyDown(with event: NSEvent) {
            guard enabled, let ruler, event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
                super.keyDown(with: event)
                return
            }
            switch event.keyCode {
            case 36, 49, 76: _ = accessibilityPerformPress()
            case 123, 124: _ = ruler.activate((event.keyCode == 123) != ruler.rtl ? -1 : 1)
            default: super.keyDown(with: event)
            }
        }
    }
}
