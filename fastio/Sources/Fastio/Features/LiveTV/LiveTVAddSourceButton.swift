import AppKit
import SwiftUI

/// The Live TV header always uses the flat 32 pt action. Match its label,
/// plus glyph and interaction states without a glass or symbol resolver.
struct LiveTVAddSourceButton: NSViewRepresentable {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let action: @MainActor () -> Void

    init(action: @escaping @MainActor () -> Void) { self.action = action }

    func makeNSView(context: Context) -> Control { Control(frame: .zero) }

    func updateNSView(_ button: Control, context: Context) {
        button.configure(enabled: context.environment.isEnabled, reduceMotion: reduceMotion,
                         reduceTransparency: reduceTransparency, action: action)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Control, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }

    static func dismantleNSView(_ button: Control, coordinator: ()) { button.action = nil }

    final class Control: NSView {
        private static let label = "Add source" as NSString
        private static let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        private static let textSize = label.size(withAttributes: [.font: font])
        private static let ink = NSColor(Theme.ink)
        private var enabled = true
        private var reduceMotion = false
        private var reduceTransparency = false
        private var hovering = false
        private var pressed = false
        var action: (@MainActor () -> Void)?

        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { enabled }
        override var intrinsicContentSize: NSSize {
            NSSize(width: ceil(Self.textSize.width) + 16 + 16 + 7 + 16, height: 32)
        }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            setAccessibilityElement(true)
            setAccessibilityRole(.button)
            setAccessibilityLabel(Self.label as String)
            setAccessibilityEnabled(true)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                           owner: self, userInfo: nil))
        }

        required init?(coder: NSCoder) { return nil }

        func configure(enabled: Bool, reduceMotion: Bool, reduceTransparency: Bool,
                       action: @escaping @MainActor () -> Void) {
            self.action = action
            guard self.enabled != enabled || self.reduceMotion != reduceMotion ||
                    self.reduceTransparency != reduceTransparency else { return }
            self.enabled = enabled
            self.reduceMotion = reduceMotion
            self.reduceTransparency = reduceTransparency
            if !enabled { pressed = false }
            setAccessibilityEnabled(enabled)
            needsDisplay = true
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let graphics = NSGraphicsContext.current?.cgContext else { return }
            graphics.saveGState()
            defer { graphics.restoreGState() }
            if pressed && !reduceMotion {
                graphics.translateBy(x: bounds.midX * 0.03, y: bounds.midY * 0.03)
                graphics.scaleBy(x: 0.97, y: 0.97)
            }
            graphics.setAlpha(enabled ? (pressed && reduceMotion ? 0.8 : 1) : 0.4)
            let capsule = NSBezierPath(roundedRect: bounds, xRadius: 16, yRadius: 16)
            (reduceTransparency ? NSColor(Theme.raised) : NSColor.white.withAlphaComponent(0.10)).setFill()
            capsule.fill()
            if enabled && hovering {
                Self.ink.withAlphaComponent(0.04).setFill()
                capsule.fill()
            }
            if enabled && window?.firstResponder === self {
                let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 15, yRadius: 15)
                ring.lineWidth = 1.5
                Self.ink.setStroke()
                ring.stroke()
            }
            let plus = NSBezierPath()
            plus.move(to: CGPoint(x: 18.5, y: bounds.midY))
            plus.line(to: CGPoint(x: 29.5, y: bounds.midY))
            plus.move(to: CGPoint(x: 24, y: bounds.midY - 5.5))
            plus.line(to: CGPoint(x: 24, y: bounds.midY + 5.5))
            plus.lineWidth = 1.5
            plus.lineCapStyle = .round
            Self.ink.setStroke()
            plus.stroke()
            Self.label.draw(at: CGPoint(x: 39, y: bounds.midY - Self.textSize.height / 2),
                            withAttributes: [.font: Self.font, .foregroundColor: Self.ink])
        }

        override func becomeFirstResponder() -> Bool { needsDisplay = true; return super.becomeFirstResponder() }
        override func resignFirstResponder() -> Bool { needsDisplay = true; return super.resignFirstResponder() }
        override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
        override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }
        override func mouseDown(with event: NSEvent) { pressed = enabled; needsDisplay = true }
        override func mouseDragged(with event: NSEvent) {
            pressed = enabled && bounds.contains(convert(event.locationInWindow, from: nil))
            needsDisplay = true
        }
        override func mouseUp(with event: NSEvent) {
            let activate = pressed && bounds.contains(convert(event.locationInWindow, from: nil))
            pressed = false
            needsDisplay = true
            if activate { _ = accessibilityPerformPress() }
        }

        override func keyDown(with event: NSEvent) {
            guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else {
                super.keyDown(with: event)
                return
            }
            switch event.keyCode {
            case 36, 49, 76:
                if !event.isARepeat { _ = accessibilityPerformPress() }
            default: super.keyDown(with: event)
            }
        }

        override func accessibilityPerformPress() -> Bool {
            guard enabled, let action else { return false }
            action()
            return true
        }
    }
}
