import AppKit
import SwiftUI

/// Horizontal position is anchored to a group, so sizing the visible buttons
/// never measures the 300 (or more) groups preceding a distant selection.
struct LiveTVGroupWindow {
    private(set) var first = 0
    private var clipped: CGFloat = 0

    mutating func jump(to index: Int) {
        first = max(0, index)
        clipped = 0
    }

    mutating func layout(count: Int, viewport: CGFloat, delta: CGFloat = 0,
                         measure: (Int) -> CGFloat) -> [(index: Int, frame: CGRect)] {
        guard count > 0, viewport > 0 else { return [] }
        let gap: CGFloat = 8
        first = min(first, count - 1)
        clipped += delta
        while first > 0 && clipped < 0 {
            first -= 1
            clipped += measure(first) + gap
        }
        clipped = max(0, clipped)
        while first < count - 1 {
            let stride = measure(first) + gap
            if clipped < stride { break }
            clipped -= stride
            first += 1
        }
        var x: CGFloat = -clipped
        var result = [(index: Int, frame: CGRect)]()
        var position = first
        while position < count && x < viewport {
            let width = measure(position)
            result.append((position, CGRect(x: x, y: 3, width: width, height: 30)))
            x += width + gap
            position += 1
        }
        // Pin the last group to the trailing edge, filling any space to its
        // left. This also handles a resize and End without visiting every item.
        if position == count && x - gap < viewport {
            var start = viewport - (x - gap + clipped)
            while start > 0 && first > 0 {
                first -= 1
                let width = measure(first)
                start -= width + gap
                result.insert((first, CGRect(x: 0, y: 3, width: width, height: 30)), at: 0)
            }
            clipped = max(0, -start)
            var origin = -clipped
            for i in result.indices {
                result[i].frame.origin.x = origin
                origin += result[i].frame.width + gap
            }
        }
        return result.filter { $0.frame.maxX > 0 }
    }
}

struct LiveTVGroupStrip: NSViewRepresentable {
    let index: IPTVChannelIndex
    let favoriteCount: Int
    let group: String
    let favorites: Bool
    let filters: LiveTVFilters

    func makeNSView(context: Context) -> Strip { Strip(frame: .zero) }
    func updateNSView(_ strip: Strip, context: Context) { strip.update(self) }
    static func dismantleNSView(_ strip: Strip, coordinator: ()) { strip.disconnect() }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Strip, context: Context) -> CGSize? {
        let width = proposal.width ?? 300
        return CGSize(width: width.isFinite ? max(0, width) : 300, height: 36)
    }

    final class Strip: NSView {
        private var source: LiveTVGroupStrip?
        private var buttons: [Int: Pill] = [:]
        private var position = LiveTVGroupWindow()
        private var lastWidth: CGFloat = 0
        var count: Int { source.map { $0.index.groups.count + 2 } ?? 0 }

        override var isFlipped: Bool { true }
        override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 36) }

        override init(frame: NSRect) {
            super.init(frame: frame)
            clipsToBounds = true
            setAccessibilityElement(true)
            setAccessibilityRole(.group)
            setAccessibilityLabel("Channel groups")
        }

        required init?(coder: NSCoder) { return nil }

        func disconnect() {
            source = nil
            position = LiveTVGroupWindow()
            buttons.values.forEach { $0.removeFromSuperview() }
            buttons.removeAll()
        }

        func update(_ next: LiveTVGroupStrip) {
            let previous = source
            source = next
            if previous?.index !== next.index {
                buttons.values.forEach { $0.removeFromSuperview() }
                buttons.removeAll()
                let selected = next.group.isEmpty ? nil : next.index.groupPosition(next.group)
                position.jump(to: selected.map { $0 + 2 } ?? 0)
                arrange()
            } else if previous?.favoriteCount != next.favoriteCount {
                buttons.removeValue(forKey: 0)?.removeFromSuperview()
                arrange()
            } else if previous?.favorites != next.favorites || previous?.group != next.group {
                updateSelection()
            }
        }

        override func layout() {
            super.layout()
            if bounds.width != lastWidth { arrange() }
        }

        private func pill(_ index: Int) -> Pill {
            if let button = buttons[index] { return button }
            let title: String
            let total: Int
            switch index {
            case 0: title = "Favourites"; total = source?.favoriteCount ?? 0
            case 1: title = "All"; total = source?.index.channels.count ?? 0
            default:
                title = source?.index.groups[index - 2] ?? ""
                total = source?.index.groupCounts[index - 2] ?? 0
            }
            let button = Pill(slot: index, title: title, total: total)
            buttons[index] = button
            return button
        }

        private func arrange(delta: CGFloat = 0) {
            lastWidth = bounds.width
            guard source != nil, bounds.width > 4 else { return }
            var window = position
            let slots = window.layout(count: count, viewport: bounds.width - 4, delta: delta) {
                self.pill($0).width
            }
            position = window
            let visible = Set(slots.map(\.index))
            for index in buttons.keys where !visible.contains(index) {
                buttons.removeValue(forKey: index)?.removeFromSuperview()
            }
            for slot in slots {
                let button = pill(slot.index)
                button.frame = slot.frame.offsetBy(dx: 2, dy: 0)
                if button.superview == nil { addSubview(button) }
            }
            updateSelection()
        }

        private func updateSelection() {
            guard let source else { return }
            for (slot, button) in buttons {
                let active = slot == 0 ? source.favorites : slot == 1 ? source.group.isEmpty : source.group == button.title
                if active != button.selected { button.selected = active }
            }
        }

        func activate(_ index: Int) {
            guard let source, (0..<count).contains(index) else { return }
            if index == 0 { source.filters.favorites.toggle() }
            else { source.filters.group = index == 1 ? "" : source.index.groups[index - 2] }
        }

        func focus(_ target: Int) {
            guard (0..<count).contains(target) else { return }
            if let button = buttons[target], bounds.contains(button.frame) {
                window?.makeFirstResponder(button)
                return
            }
            let trailing = target > position.first
            position.jump(to: target)
            // On arrow navigation only reveal what was clipped. Keep the
            // adjacent group in view so a one-step move is easy to reverse.
            arrange(delta: trailing ? min(0, pill(target).width - (bounds.width - 4)) : 0)
            if let button = buttons[target] { window?.makeFirstResponder(button) }
        }

        override func scrollWheel(with event: NSEvent) {
            let movement = event.scrollingDeltaX == 0 ? event.scrollingDeltaY : event.scrollingDeltaX
            let distance = -movement * (event.hasPreciseScrollingDeltas ? 1 : 22)
            arrange(delta: min(bounds.width, max(-bounds.width, distance)))
        }

        override func accessibilityPerformIncrement() -> Bool {
            guard let last = buttons.keys.max(), last + 1 < count else { return false }
            focus(last + 1)
            return true
        }

        override func accessibilityPerformDecrement() -> Bool {
            guard position.first > 0 else { return false }
            focus(position.first - 1)
            return true
        }
    }

    private final class Pill: NSView {
        private static let font = NSFont.systemFont(ofSize: 13)
        private static let bold = NSFont.systemFont(ofSize: 13, weight: .semibold)
        private static let mono = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let slot: Int
        let title: String
        let width: CGFloat
        private let label: String
        private let count: String
        private let countWidth: CGFloat
        private var hover = false
        var selected = false {
            didSet {
                setAccessibilitySelected(selected)
                needsDisplay = true
            }
        }
        private var strip: Strip? { superview as? Strip }
        override var acceptsFirstResponder: Bool { true }
        override var isFlipped: Bool { true }
        override var focusRingMaskBounds: NSRect { bounds }
        override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 15, yRadius: 15).fill() }

        init(slot: Int, title: String, total: Int) {
            self.slot = slot
            self.title = title
            let text = String(title.prefix(80))
            let number = total.formatted()
            let numberWidth = ceil((number as NSString).size(withAttributes: [.font: Pill.mono]).width)
            let titleWidth = ceil((text as NSString).size(withAttributes: [.font: Pill.bold]).width)
            label = text
            count = number
            countWidth = numberWidth
            width = min(180, titleWidth) + 32 + numberWidth
            super.init(frame: .zero)
            focusRingType = .exterior
            setAccessibilityElement(true)
            setAccessibilityRole(.button)
            setAccessibilityLabel(title)
            setAccessibilityValue(total == 1 ? "1 channel" : "\(count) channels")
            if titleWidth > 180 || title != label { toolTip = title }
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                           owner: self, userInfo: nil))
        }

        required init?(coder: NSCoder) { return nil }
        override func mouseEntered(with event: NSEvent) { hover = true; needsDisplay = true }
        override func mouseExited(with event: NSEvent) { hover = false; needsDisplay = true }
        override func mouseUp(with event: NSEvent) {
            if bounds.contains(convert(event.locationInWindow, from: nil)) { strip?.activate(slot) }
        }
        override func mouseDown(with event: NSEvent) {}
        override func accessibilityPerformPress() -> Bool {
            guard let strip else { return false }
            strip.activate(slot)
            return true
        }
        override func keyDown(with event: NSEvent) {
            switch event.keyCode {
            case 36, 49, 76: strip?.activate(slot)
            case 123: strip?.focus(slot - 1)
            case 124: strip?.focus(slot + 1)
            case 115: strip?.focus(0)
            case 119: if let strip { strip.focus(strip.count - 1) }
            default: super.keyDown(with: event)
            }
        }

        override func draw(_ dirtyRect: NSRect) {
            NSColor(selected ? Theme.ink : hover ? Theme.fill2 : Theme.fill).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 15, yRadius: 15).fill()
            let ink = NSColor(selected ? Theme.canvas : Theme.ink2)
            let secondary = NSColor(selected ? Theme.canvas.opacity(0.6) : Theme.ink3)
            let rect = NSRect(x: 13, y: 7, width: width - 32 - countWidth, height: 17)
            (label as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                      attributes: [.font: selected ? Pill.bold : Pill.font, .foregroundColor: ink], context: nil)
            (count as NSString).draw(at: NSPoint(x: width - 13 - countWidth, y: 8),
                                     withAttributes: [.font: Pill.mono, .foregroundColor: secondary])
        }
    }
}
