import AppKit
import SwiftUI

/// The scroll document describes the entire lineup, but has no backing image
/// or drawing of its own. Only rows intersecting the clip view have views.
struct LiveTVChannelList: NSViewRepresentable {
    let rows: IPTVChannelRows
    let guide: IPTVGuide
    let favorites: Set<String>
    let playingID: String?
    let now: Date
    let column: CGFloat
    let timeline: CGFloat
    let window: LiveTVGuideWindow
    let hasGuide: Bool
    let probe: LiveTVRenderProbe?
    let rowLimit: Int
    let resetKey: LiveTVFilters.Request
    var isFiltering = false
    let play: (IPTVChannel) -> Void
    let toggleFavorite: (IPTVChannel) -> Void

    private static let height: CGFloat = 44
    private var count: Int { isFiltering ? 0 : min(rows.count, max(0, rowLimit)) }

    func makeNSView(context: Context) -> ListView { ListView(frame: .zero) }
    func updateNSView(_ view: ListView, context: Context) { view.update(self) }
    static func dismantleNSView(_ view: ListView, coordinator: ()) { view.clear() }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ListView, context: Context) -> CGSize? {
        let width = proposal.width ?? 0, height = proposal.height ?? 0
        return CGSize(width: width.isFinite ? max(0, width) : 0, height: height.isFinite ? max(0, height) : 0)
    }

    static func visibleSlots(in rect: CGRect, count: Int) -> Range<Int> {
        guard count > 0, rect.width.isFinite, rect.width > 0, rect.height > 0,
              rect.minY.isFinite, rect.maxY.isFinite else { return 0..<0 }
        let top = min(CGFloat(count), max(0, (rect.minY / height).rounded(.down)))
        let end = min(CGFloat(count), max(top, (rect.maxY / height).rounded(.up)))
        return (Int(exactly: top) ?? count)..<(Int(exactly: end) ?? count)
    }

    private final class Document: NSView {
        override var isFlipped: Bool { true }
    }

    final class ListView: NSScrollView {
        private let document = Document(frame: .zero)
        private var model: LiveTVChannelList?
        private var visible: [Int: RowView] = [:]
        private var times: [Date: (text: String, size: CGSize)] = [:]
        private var titles: [String: CGSize] = [:]
        private var locale = Locale.current
        private var zone = TimeZone.current
        private var updating = false
        private var viewportHeight: CGFloat = 0
        private(set) var selectedSlot: Int?
        private var attachedSlots = 0..<0
        // A filtered result also has to resize and reveal the suspended
        // document. Leave room for that work and the active field editor.
        private var rowsPerLayout: Int { model?.resetKey.needsFiltering == true ? 2 : 4 }
        private var preparedCount: Int?
        private var continuation: Task<Void, Never>?
        var slots: Range<Int> {
            if model?.isFiltering == true { return 0..<0 }
            guard let preparedCount, attachedSlots.lowerBound == 0 else { return attachedSlots }
            return 0..<min(preparedCount, attachedSlots.upperBound)
        }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            drawsBackground = false
            borderType = .noBorder
            hasHorizontalScroller = false
            horizontalScrollElasticity = .none
            scrollerStyle = .overlay
            autohidesScrollers = true
            hasVerticalScroller = true
            verticalLineScroll = LiveTVChannelList.height
            documentView = document
            document.setAccessibilityElement(true)
            document.setAccessibilityRole(.group)
            document.setAccessibilityLabel("Live TV channels")
            setAccessibilityHelp("Use Up and Down to select, Return to play, or F to toggle a favourite.")
        }

        required init?(coder: NSCoder) { return nil }

        func clear() {
            model = nil
            selectedSlot = nil
            discardRows()
        }

        private func discardRows() {
            finishBatch()
            if !visible.isEmpty { document.subviews = [] }
            visible.removeAll(keepingCapacity: true)
            times.removeAll()
            titles.removeAll()
            attachedSlots = 0..<0
        }

        /// Keep only the current viewport's empty native containers during a
        /// search. Its results start at the top, even after a deep scroll.
        private func suspendRows() {
            document.isHidden = true
            document.setAccessibilityHidden(true)
            for (offset, slot) in attachedSlots.enumerated() {
                guard let row = visible[slot] else { continue }
                row.suspend(as: offset)
                if offset != slot {
                    visible[slot] = nil
                    visible[offset] = row
                }
            }
            attachedSlots = 0..<visible.count
        }

        // Neighbouring listings often share start times and programme names.
        // Bound both caches independently of the size of the scrolling lineup.
        fileprivate func time(at date: Date, font: NSFont) -> (text: String, size: CGSize) {
            if let cached = times[date] { return cached }
            let text = liveTVTime(date)
            var size = (text as NSString).size(withAttributes: [.font: font])
            size.width = ceil(size.width)
            if times.count >= 64 { times.removeAll(keepingCapacity: true) }
            times[date] = (text, size)
            return (text, size)
        }

        fileprivate func titleSize(_ title: String, font: NSFont) -> CGSize {
            if let cached = titles[title] { return cached }
            let size = (title as NSString).size(withAttributes: [.font: font])
            if titles.count >= 128 { titles.removeAll(keepingCapacity: true) }
            if title.utf8.count <= 512 { titles[title] = size }
            return size
        }

        func update(_ next: LiveTVChannelList) {
            let changedSource = model?.rows.index !== next.rows.index
            let reset = changedSource || model?.resetKey != next.resetKey || model?.isFiltering == true
            // Labels describe absolute start times, including across a
            // half-hour rollover. A new clock reading does not change them.
            if locale != .current || zone != .current {
                locale = .current
                zone = .current
                times.removeAll(keepingCapacity: true)
                for row in visible.values { row.needsDisplay = true }
            }
            model = next
            if reset {
                select(nil)
                if changedSource { discardRows() }
                else { finishBatch() }
                if next.count > rowsPerLayout {
                    // Reveal one actionable result with the document resize.
                    // Small viewports that fit in a batch remain synchronous.
                    let revealing = document.isHidden && next.resetKey.needsFiltering && attachedSlots.count > rowsPerLayout
                    preparedCount = revealing ? 1 : rowsPerLayout
                }
            } else if let slot = selectedSlot, slot >= next.count {
                selectedSlot = nil
            }
            if next.isFiltering, !document.isHidden { suspendRows() }
            synchronize(reset: reset, changed: true)
            if !next.isFiltering, document.isHidden {
                // Unfinished slots have no content or actions until their
                // batch is ready, so it is safe to show the first results.
                document.setAccessibilityHidden(false)
                document.isHidden = false
            }
        }

        override func layout() {
            super.layout()
            synchronize()
        }

        override func reflectScrolledClipView(_ clip: NSClipView) {
            super.reflectScrolledClipView(clip)
            if clip === contentView { synchronize() }
        }

        override func viewDidHide() {
            super.viewDidHide()
            discardRows()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            synchronize()
        }

        private func finishBatch() {
            continuation?.cancel()
            continuation = nil
            preparedCount = nil
        }

        /// Publish the final document height once, including on first mount.
        /// Build the native rows of each new viewport over successive layouts
        /// without toggling the scrollbar or changing the clip view geometry.
        private func prepareRows(in range: Range<Int>) {
            guard let preparedCount, !range.isEmpty else { return }
            guard range.lowerBound == 0, range.count > preparedCount else {
                finishBatch()
                return
            }
            guard continuation == nil else { return }
            continuation = Task { [weak self] in
                guard !Task.isCancelled else { return }
                await BrowseMount.afterLayout()
                guard !Task.isCancelled, let self else { return }
                self.continuation = nil
                self.preparedCount = preparedCount + self.rowsPerLayout
                self.synchronize(changed: true, continuingAt: preparedCount)
            }
        }

        private func synchronize(reset: Bool = false, changed: Bool = false, continuingAt: Int? = nil) {
            guard let model, !updating else { return }
            updating = true
            defer { updating = false }
            if model.isFiltering {
                // Avoid collapsing and re-expanding the scroll document for
                // each keystroke. There are no actionable rows in this state.
                if isHiddenOrHasHiddenAncestor || bounds.width <= 0 || bounds.height <= 0 { discardRows() }
                return
            }
            let clip = contentView
            let height = LiveTVChannelList.height
            guard clip.bounds.width.isFinite, clip.bounds.height.isFinite else { discardRows(); return }
            let size = CGSize(width: clip.bounds.width, height: CGFloat(model.count) * height)
            let resized = size.height != document.frame.height || viewportHeight != clip.bounds.height
            viewportHeight = clip.bounds.height
            if size != document.frame.size { document.setFrameSize(size) }
            if reset || resized {
                let limit = max(0, size.height - viewportHeight)
                let y = reset ? 0 : min(limit, max(0, clip.bounds.minY))
                let target = CGPoint(x: 0, y: y)
                if clip.bounds.origin != target {
                    clip.scroll(to: target)
                    reflectScrolledClipView(clip)
                }
            }
            guard !isHiddenOrHasHiddenAncestor, bounds.width > 0, bounds.height > 0 else {
                if !visible.isEmpty { discardRows() }
                return
            }
            let range = LiveTVChannelList.visibleSlots(in: clip.bounds, count: model.count)
            let sameViewport = range == attachedSlots && (range.isEmpty || visible[range.lowerBound]?.frame.width == size.width)
            guard changed || !sameViewport else { return }
            prepareRows(in: range)
            // Only the newly revealed slots need schedule lookups, layout
            // and controls. Scrolling or resizing still reconciles every row.
            if let continuingAt, sameViewport, range.lowerBound == 0, continuingAt < range.upperBound {
                populate(continuingAt..<slots.upperBound, model: model, width: size.width)
                return
            }
            for slot in attachedSlots where !range.contains(slot) {
                visible.removeValue(forKey: slot)?.removeFromSuperview()
            }
            attachedSlots = range
            if let preparedCount {
                // Retain the container but never leave a stale label,
                // interrupted click or VoiceOver action in the viewport.
                for slot in range.dropFirst(preparedCount) {
                    if let row = visible[slot], row.row != nil { row.suspend(as: slot) }
                }
            }
            populate(slots, model: model, width: size.width)
        }

        private func populate(_ range: Range<Int>, model: LiveTVChannelList, width: CGFloat) {
            let height = LiveTVChannelList.height
            for slot in range {
                let row = visible[slot]
                let position = model.rows.position(at: slot)
                let frame = CGRect(x: 0, y: CGFloat(slot) * height, width: width, height: height)
                if row?.frame != frame { row?.frame = frame }
                guard let content = VisibleRow(position: position, model: model, previous: row?.row) else { continue }
                if let row {
                    row.update(content)
                } else {
                    let view = RowView(slot: slot, row: content, frame: frame)
                    visible[slot] = view
                    // Keep the accessibility traversal in channel order even
                    // when the newly revealed rows precede every retained row.
                    let previous = visible[slot - 1]
                    document.addSubview(view, positioned: previous == nil ? .below : .above, relativeTo: previous)
                }
            }
        }

        override var acceptsFirstResponder: Bool { true }
        override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            if let slot = selectedSlot, slots.contains(slot) { visible[slot]?.needsDisplay = true }
            else { select(slots.first) }
            return true
        }
        override func resignFirstResponder() -> Bool {
            guard super.resignFirstResponder() else { return false }
            if let selectedSlot { visible[selectedSlot]?.needsDisplay = true }
            return true
        }

        private func select(_ slot: Int?) {
            let old = selectedSlot
            selectedSlot = slot
            if let old { visible[old]?.needsDisplay = true }
            if let slot { visible[slot]?.needsDisplay = true }
        }

        func move(to slot: Int) {
            guard let model, model.count > 0, !slots.isEmpty else { return }
            let target = max(0, min(model.count - 1, slot))
            if let preparedCount, target >= preparedCount {
                finishBatch()
                synchronize(changed: true)
            }
            let height = LiveTVChannelList.height
            let top = CGFloat(target) * height
            let clip = contentView
            let offset = max(top - max(0, clip.bounds.height - height), min(clip.bounds.minY, top))
            if offset != clip.bounds.minY {
                clip.scroll(to: CGPoint(x: 0, y: offset))
                reflectScrolledClipView(clip)
            }
            select(target)
        }

        private func move(by delta: Int) {
            let selection = selectedSlot.flatMap { slots.contains($0) ? $0 : nil }
            let base = selection ?? (slots.lowerBound + (delta > 0 ? -1 : 1))
            move(to: base + delta)
        }

        override func keyDown(with event: NSEvent) {
            guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
                super.keyDown(with: event)
                return
            }
            let rows = max(0, contentView.bounds.height / LiveTVChannelList.height).rounded(.down)
            let page = max(1, min(model?.count ?? 0, Int(exactly: rows) ?? 0) - 1)
            switch event.keyCode {
            case 125: move(by: 1)
            case 126: move(by: -1)
            case 121: move(by: page)
            case 116: move(by: -page)
            case 115: move(to: 0)
            case 119: move(to: (model?.count ?? 0) - 1)
            case 36, 49, 76:
                if let slot = selectedSlot, let view = visible[slot] { activate(view, favorite: false) }
            default:
                if event.charactersIgnoringModifiers?.lowercased() == "f" {
                    if !event.isARepeat, let slot = selectedSlot, let view = visible[slot] { activate(view, favorite: true) }
                } else { super.keyDown(with: event) }
            }
        }

        override func accessibilityPerformIncrement() -> Bool {
            guard let model, !slots.isEmpty, slots.upperBound < model.count else { return false }
            move(to: slots.upperBound)
            return true
        }

        override func accessibilityPerformDecrement() -> Bool {
            guard slots.lowerBound > 0 else { return false }
            move(to: slots.lowerBound - 1)
            return true
        }

        @discardableResult
        fileprivate func activate(_ view: RowView, favorite: Bool) -> Bool {
            guard let model, !model.isFiltering, !isHiddenOrHasHiddenAncestor, !document.isHidden,
                  visible[view.slot] === view, slots.contains(view.slot), let row = view.row else { return false }
            select(view.slot)
            if favorite { model.toggleFavorite(row.channel) }
            else { model.play(row.channel) }
            return true
        }
    }

    /// Match immutable channel positions inside the current lineup. A clock
    /// change only invalidates rows with a schedule, and scrolling only creates
    /// the rows that crossed a viewport edge.
    fileprivate struct VisibleRow {
        let position: Int
        let channel: IPTVChannel
        let schedule: IPTVGuide.Schedule?
        let now: Date
        let window: LiveTVGuideWindow
        let column: CGFloat
        let timeline: CGFloat
        let hasGuide: Bool
        let favorite: Bool
        let playing: Bool
        let cells: [LiveTVGuideCell]
        let current: IPTVProgramme?

        init?(position: Int, model: LiveTVChannelList, previous: Self?) {
            self.position = position
            channel = model.rows.index.channels[position]
            schedule = model.guide.schedule(for: channel)
            now = model.now
            window = model.window
            column = model.column
            timeline = model.timeline
            hasGuide = model.hasGuide
            favorite = model.favorites.contains(channel.id)
            playing = model.playingID == channel.id
            if let previous, previous.position == position, previous.schedule === schedule, previous.column == column,
               previous.timeline == timeline, previous.hasGuide == hasGuide,
               previous.favorite == favorite, previous.playing == playing,
               schedule == nil || (previous.now == now && previous.window == window) { return nil }
            if let schedule {
                if let previous, previous.schedule === schedule, previous.timeline == timeline, previous.window == window {
                    cells = previous.cells
                } else {
                    cells = window.cells(schedule.programmes(from: window.start, to: window.end), width: timeline)
                }
            } else { cells = [] }
            // VoiceOver reports live programming even when the visible
            // window has been shifted ahead or the timeline is collapsed.
            current = schedule?.current(at: now)
            if schedule != nil { model.probe?.refreshed() }
        }

        func needsRedraw(after previous: Self?) -> Bool {
            guard let previous, previous.position == position, previous.schedule === schedule,
                  previous.column == column, previous.timeline == timeline,
                  previous.hasGuide == hasGuide, previous.window == window,
                  previous.favorite == favorite, previous.playing == playing else { return true }
            return cells.contains {
                $0.changesAppearance(from: previous.now, to: now, playing: playing, window: window, timeline: timeline)
            }
        }
    }

    /// Independent VoiceOver targets for the row's two actions. The row owns
    /// pointer tracking so that the whole programme strip remains clickable.
    private final class Action: NSView {
        let favorite: Bool

        init(_ label: String, favorite: Bool) {
            self.favorite = favorite
            super.init(frame: .zero)
            setAccessibilityElement(true)
            setAccessibilityRole(.button)
            setAccessibilityLabel(label)
        }

        required init?(coder: NSCoder) { return nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func accessibilityPerformPress() -> Bool {
            guard let row = superview as? RowView, let list = row.enclosingScrollView as? ListView else { return false }
            return list.activate(row, favorite: favorite)
        }
    }

    fileprivate final class RowView: NSView {
        private static let name = NSFont.systemFont(ofSize: 13, weight: .semibold)
        private static let title = NSFont.systemFont(ofSize: 13)
        private static let small = NSFont.systemFont(ofSize: 12)
        private static let mono = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        private static let ink = NSColor(Theme.ink)
        private static let secondary = NSColor(Theme.ink2)
        private static let muted = NSColor(Theme.ink3)
        private static let raised = NSColor(Theme.raised)
        private static let surface = NSColor(Theme.surface)
        private static let singleLine: NSParagraphStyle = {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            return paragraph
        }()

        private(set) var slot: Int
        private(set) var row: VisibleRow?
        private var controls: (play: Action, favorite: Action)?
        private var hover = false
        private var pressedFavorite: Bool?
        private var list: ListView? { enclosingScrollView as? ListView }

        override var isFlipped: Bool { true }

        init(slot: Int, row: VisibleRow, frame: CGRect) {
            self.slot = slot
            super.init(frame: frame)
            clipsToBounds = true
            setAccessibilityElement(false)
            update(row)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                           owner: self, userInfo: nil))
        }

        required init?(coder: NSCoder) { return nil }

        func suspend(as slot: Int) {
            pressedFavorite = nil
            hover = false
            row = nil
            controls = nil
            subviews = []
            self.slot = slot
            needsDisplay = true
        }

        func update(_ next: VisibleRow) {
            // Keep the row and tracking area in the document on regrouping.
            // Retire both controls when the slot changes channel so a stale
            // accessibility action or interrupted click can never retarget.
            let configure = row?.position != next.position
            if configure {
                pressedFavorite = nil
                let play = Action("Play " + next.channel.name, favorite: false)
                let favorite = Action("Toggle favorite for " + next.channel.name, favorite: true)
                controls = (play, favorite)
            }
            guard let (play, favorite) = controls else { return }
            if configure || row?.column != next.column {
                let playWidth = max(0, next.column - 40)
                play.frame = CGRect(x: 0, y: 0, width: playWidth, height: bounds.height)
                favorite.frame = CGRect(x: playWidth, y: 8, width: min(28, max(0, next.column)), height: 28)
            }
            if configure || row?.favorite != next.favorite {
                favorite.setAccessibilityValue(next.favorite ? "Favourite" : "")
                favorite.setAccessibilitySelected(next.favorite)
            }
            if configure || row?.playing != next.playing { play.setAccessibilitySelected(next.playing) }
            if configure || row?.current != next.current {
                play.setAccessibilityValue(next.current.map { "On now, " + $0.title } ?? "")
            }
            // Attach the controls only once their frames and accessibility
            // values are final, so AppKit sees one complete replacement.
            if configure { subviews = [play, favorite] }
            let redraw = next.needsRedraw(after: row)
            row = next
            if redraw { needsDisplay = true }
        }

        override func mouseEntered(with event: NSEvent) { hover = true; needsDisplay = true }
        override func mouseExited(with event: NSEvent) { hover = false; needsDisplay = true }

        override func mouseDown(with event: NSEvent) {
            guard let list, let favorite = controls?.favorite else { return }
            window?.makeFirstResponder(list)
            pressedFavorite = favorite.frame.contains(convert(event.locationInWindow, from: nil))
        }

        override func mouseUp(with event: NSEvent) {
            defer { pressedFavorite = nil }
            let point = convert(event.locationInWindow, from: nil)
            guard let pressedFavorite, let favorite = controls?.favorite, bounds.contains(point),
                  favorite.frame.contains(point) == pressedFavorite else { return }
            list?.activate(self, favorite: pressedFavorite)
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let row else { return }
            let selected = list?.selectedSlot == slot && window?.firstResponder === list
            if row.playing || hover {
                Self.ink.withAlphaComponent(row.playing ? 0.035 : 0.025).setFill()
                bounds.fill()
            }
            Self.ink.withAlphaComponent(0.05).setFill()
            CGRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
            let label = CGRect(x: 0, y: 4, width: row.column, height: 36)
            if selected {
                Self.ink.setStroke()
                let ring = NSBezierPath(roundedRect: label.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6)
                ring.lineWidth = 1.5
                ring.stroke()
            }
            text(String(row.position + 1), x: 0, width: 40, font: Self.mono, color: Self.muted)
            text(row.channel.name, x: 40, width: row.column - 84, font: Self.name,
                 color: row.playing ? Self.ink : Self.ink.withAlphaComponent(0.9))
            if row.favorite || hover || selected { star(filled: row.favorite) }
            guard row.timeline > 0 else { return }
            if row.schedule != nil, let list {
                for cell in row.cells where cell.frame.width > 0 { programme(cell, row: row, list: list) }
            } else if row.hasGuide {
                let rect = CGRect(x: row.column + 2, y: 4, width: max(0, row.timeline - 4), height: 36)
                Self.surface.withAlphaComponent(0.5).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
                text("No guide", x: rect.minX + 10, width: rect.width - 20, font: Self.small, color: Self.muted)
            } else {
                text(row.channel.group, x: row.column, width: row.timeline, font: Self.small, color: Self.muted)
            }
        }

        private func star(filled: Bool) {
            guard let favorite = controls?.favorite else { return }
            let path = NSBezierPath()
            for corner in 0..<10 {
                let angle = CGFloat(corner) * .pi / 5
                let radius: CGFloat = corner.isMultiple(of: 2) ? 6.5 : 3
                let point = CGPoint(x: favorite.frame.midX + sin(angle) * radius,
                                    y: favorite.frame.midY - cos(angle) * radius)
                if corner == 0 { path.move(to: point) } else { path.line(to: point) }
            }
            path.close()
            path.lineJoinStyle = .round
            if filled {
                Self.secondary.set()
                path.fill()
            } else { Self.muted.setStroke() }
            path.stroke()
        }

        private func text(_ string: String, x: CGFloat, width: CGFloat, font: NSFont, color: NSColor,
                          measured: CGSize? = nil) {
            guard width > 0 else { return }
            let height = ceil(font.ascender - font.descender + font.leading)
            let rect = CGRect(x: x, y: bounds.midY - height / 2, width: width, height: height)
            // Repeated guide labels already have a measured size. Skip
            // paragraph layout when the entire line fits in its cell.
            if let measured, measured.width <= width, measured.height <= height {
                (string as NSString).draw(at: rect.origin, withAttributes: [.font: font, .foregroundColor: color])
                return
            }
            (string as NSString).draw(in: rect, withAttributes: [.font: font, .foregroundColor: color,
                                                                  .paragraphStyle: Self.singleLine])
        }

        private func programme(_ cell: LiveTVGuideCell, row: VisibleRow, list: ListView) {
            let live = cell.isCurrent(at: row.now)
            let frame = cell.frame.offsetBy(dx: row.column, dy: 0)
            let shape = NSBezierPath(roundedRect: frame, xRadius: 6, yRadius: 6)
            (live ? Self.raised : Self.surface).setFill()
            shape.fill()
            Self.ink.withAlphaComponent(live && row.playing ? 0.14 : 0.06).setStroke()
            if frame.width > 1 {
                NSBezierPath(roundedRect: frame.insetBy(dx: 0.5, dy: 0.5), xRadius: 5.5, yRadius: 5.5).stroke()
            }
            if live && row.playing {
                let nowX = row.window.x(row.now, width: row.timeline)
                NSGraphicsContext.saveGraphicsState()
                shape.addClip()
                NSColor(Theme.lamp).setFill()
                CGRect(x: frame.minX, y: frame.maxY - 2, width: cell.progressWidth(nowX: nowX), height: 2).fill()
                NSGraphicsContext.restoreGraphicsState()
            }
            guard frame.width >= 28 else { return }
            let programme = cell.programme
            let time = frame.width >= 140 ? list.time(at: programme.start, font: Self.mono) : nil
            let size = list.titleSize(programme.title, font: Self.title)
            let title = cell.titleFrame(size: size, timeWidth: time?.size.width).offsetBy(dx: row.column, dy: 0)
            let color = live ? Self.ink : programme.stop <= row.now ? Self.muted : Self.secondary
            text(programme.title, x: title.minX, width: title.width, font: Self.title, color: color, measured: size)
            if let time {
                text(time.text, x: title.maxX + 8, width: time.size.width, font: Self.mono,
                     color: Self.muted, measured: time.size)
            }
        }
    }
}
