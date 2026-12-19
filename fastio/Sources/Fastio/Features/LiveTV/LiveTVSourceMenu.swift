import AppKit
import SwiftUI

/// The closed control only needs a label and a chevron. Avoid instantiating
/// NSButtonCell and resolving symbol catalog variants for either menu.
struct LiveTVSourceMenu: NSViewRepresentable {
    struct Entry {
        let title: String
        var selected = false
        var destructive = false
        let perform: @MainActor () -> Void
    }

    let title: String
    let entries: @MainActor () -> [Entry]

    func makeNSView(context: Context) -> MenuButton {
        let button = MenuButton(frame: .zero)
        button.title = title
        return button
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MenuButton, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }

    func updateNSView(_ button: MenuButton, context: Context) {
        if button.title != title { button.title = title }
        button.isEnabled = context.environment.isEnabled
        button.entries = entries
    }

    final class MenuButton: NSView {
        var entries: @MainActor () -> [Entry] = { [] }
        private static let font = NSFont.systemFont(ofSize: 13)
        private static let ink = NSColor(Theme.ink)
        private var label = ""
        private var labelWidth: CGFloat = 0
        var title = "" {
            didSet {
                // Retain the full name for VoiceOver, the menu and the tooltip.
                let previousWidth = labelWidth
                label = String(title.prefix(80))
                let size = (label as NSString).size(withAttributes: [.font: Self.font])
                labelWidth = min(176, ceil(size.width))
                setAccessibilityLabel(title)
                toolTip = size.width > labelWidth || label != title ? title : nil
                if superview != nil, labelWidth != previousWidth { invalidateIntrinsicContentSize() }
                needsDisplay = true
            }
        }
        var isEnabled = true {
            didSet {
                guard oldValue != isEnabled else { return }
                setAccessibilityEnabled(isEnabled)
                needsDisplay = true
            }
        }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            setAccessibilityElement(true)
            setAccessibilityRole(.menuButton)
            setAccessibilityEnabled(true)
            focusRingType = .exterior
        }

        required init?(coder: NSCoder) { return nil }
        override var acceptsFirstResponder: Bool { isEnabled }
        override var isFlipped: Bool { true }
        override var intrinsicContentSize: NSSize { NSSize(width: labelWidth + 22, height: 28) }
        override var firstBaselineOffsetFromTop: CGFloat { 19 }
        override var lastBaselineOffsetFromBottom: CGFloat { 9 }
        override var focusRingMaskBounds: NSRect { bounds }
        override func drawFocusRingMask() {
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }

        override func draw(_ dirtyRect: NSRect) {
            let ink = isEnabled ? Self.ink : Self.ink.withAlphaComponent(0.4)
            let rect = NSRect(x: 2, y: bounds.midY - 8, width: max(0, bounds.width - 22), height: 17)
            (label as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                     attributes: [.font: Self.font, .foregroundColor: ink], context: nil)
            let chevron = NSBezierPath()
            chevron.move(to: NSPoint(x: bounds.maxX - 12, y: bounds.midY - 2))
            chevron.line(to: NSPoint(x: bounds.maxX - 8, y: bounds.midY + 2))
            chevron.line(to: NSPoint(x: bounds.maxX - 4, y: bounds.midY - 2))
            chevron.lineWidth = 1.5
            chevron.lineJoinStyle = .round
            chevron.lineCapStyle = .round
            ink.setStroke()
            chevron.stroke()
        }

        override func mouseDown(with event: NSEvent) { showMenu() }

        override func keyDown(with event: NSEvent) {
            // Return, keypad Enter, Space and the vertical arrows open a menu.
            switch event.keyCode {
            case 36, 76, 49, 125, 126: showMenu()
            default: super.keyDown(with: event)
            }
        }

        func makeMenu() -> NSMenu {
            let menu = NSMenu(title: title)
            for entry in entries() {
                let item = menu.addItem(withTitle: entry.title, action: #selector(choose(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = entry
                if entry.selected { item.state = .on }
                if entry.destructive {
                    item.attributedTitle = NSAttributedString(string: entry.title, attributes: [.foregroundColor: NSColor.systemRed])
                }
            }
            return menu
        }

        private func showMenu() {
            guard isEnabled else { return }
            let point = NSPoint(x: bounds.minX, y: bounds.maxY + 4)
            makeMenu().popUp(positioning: nil, at: point, in: self)
        }

        override func accessibilityPerformPress() -> Bool { accessibilityPerformShowMenu() }

        override func accessibilityPerformShowMenu() -> Bool {
            guard isEnabled else { return false }
            showMenu()
            return true
        }

        @objc private func choose(_ item: NSMenuItem) {
            guard isEnabled, let entry = item.representedObject as? Entry else { return }
            entry.perform()
        }
    }
}
