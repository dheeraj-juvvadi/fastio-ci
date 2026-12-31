import AppKit
import FastioRecsBridge
import Observation
import QuartzCore
import SwiftUI

/// One fixed-height document per ordinary shelf. Vertical movement never
/// changes its horizontal viewport, focus targets, text or artwork request.
struct HomePosterLane: NSViewRepresentable {
    let artwork: HomeShelfArtwork
    let id: String
    let padding: CGFloat
    let recommendations: [RecsPage.Card]
    let open: ((MediaItem) -> Void)?
    let play: ((MediaItem) -> Void)?
    @Environment(\.horizontalBrowseMemory) private var memory
    @Environment(\.screenIsActive) private var active
    @Environment(\.mountsBrowseContent) private var mounted
    @Environment(\.homeScrollActivity) private var activity
    @Environment(\.nuvioOptions) private var presenter
    @Environment(\.preheatCoordinator) private var preheat

    let controller: Controller
    var membership: NuvioPosterIndex? = nil
    var showLibrary = true
    struct Hover: Equatable {
        let index: Int?
        let x: CGFloat
        let edges: BrowseRowViewport
    }

    @MainActor @Observable final class Controller {
        @ObservationIgnored weak var view: Slot?
        @ObservationIgnored var nearby = false
        @ObservationIgnored var preparesArtwork = false
        @ObservationIgnored var visible = false
        @ObservationIgnored var inside = false
        var hover: Hover?

        func setVisible(_ value: Bool) {
            guard nearby != value else { return }
            nearby = value
            view?.refresh()
        }
        func prepareArtwork(_ value: Bool) {
            guard preparesArtwork != value else { return }
            preparesArtwork = value
            view?.activeView?.prepareArtwork(value)
        }
        func seen(_ value: Bool) {
            guard visible != value else { return }
            visible = value
            view?.activeView?.updateExposure()
        }
        func track(_ point: CGPoint?) {
            if point != nil && !inside { view?.activeView?.refreshPointer() }
            else { view?.activeView?.track(point) }
        }
        func clearPointer() {
            inside = false
            view?.activeView?.track(nil)
        }
        func page(_ direction: Int) { view?.activeView?.page(direction) }
        func open(_ index: Int, expected: MediaItem) {
            view?.activeView?.select(index, play: false, expected: expected)
        }
        func focus(_ index: Int) -> Bool { view?.activeView?.focus(index) == true }
    }

    final class Slot: NSView {
        private var model: HomePosterLane?

        fileprivate var activeView: Scroller?
        override var isFlipped: Bool { true }
        override var wantsUpdateLayer: Bool { true }
        override func updateLayer() {}
        override func viewDidUnhide() {
            super.viewDidUnhide()
            if activeView == nil, model?.controller.nearby == true { needsLayout = true }
        }
        override func layout() {
            super.layout()
            guard !bounds.isEmpty else { return }
            if let activeView {
                if activeView.frame != bounds { activeView.frame = bounds }
            } else if model?.controller.nearby == true {
                refresh()
            }
        }
        func refresh() {
            guard let model, model.mounted, model.controller.nearby else {
                guard let previous = activeView else { return }
                activeView = nil
                previous.disconnect()
                previous.removeFromSuperview()
                return
            }
            if let activeView {
                activeView.update(model)
            } else if !bounds.isEmpty {
                // A marker can arrive before AppKit sizes the slot. Consume
                // the horizontal restore only once the row has real bounds.
                let next = Scroller(frame: bounds)
                activeView = next
                addSubview(next)
                next.update(model)
            }
        }
        func configure(_ next: HomePosterLane?) {
            if let model, model.controller.view === self {
                if model.id != next?.id || model.activity !== next?.activity || model.controller !== next?.controller {
                    model.activity?.remove(model.controller, for: model.id)
                    model.controller.view = nil
                }
            }
            model = next
            if let next {
                next.controller.view = self
                next.activity?.register(next.controller, for: next.id)
            }
            refresh()
        }
    }
    func makeNSView(context: Context) -> Slot { Slot(frame: .zero) }
    func updateNSView(_ view: Slot, context: Context) { view.configure(self) }
    static func dismantleNSView(_ view: Slot, coordinator: ()) { view.configure(nil) }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Slot, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return .init(width: max(0, width), height: artwork.metrics.laneHeight)
    }

    static let height = HomeShelfArtwork.size.height + 64
    static let top: CGFloat = 20
    static let step = HomeShelfArtwork.stride

    private final class Document: NSView {
        override var isFlipped: Bool { true }
        override var wantsUpdateLayer: Bool { true }
        override func updateLayer() {}
    }

    final class Scroller: NSScrollView, PreheatTargetSource {
        private let document = Document(frame: .zero)
        private let artwork = HomeShelfArtwork.Strip(frame: .zero)
        private var model: HomePosterLane?
        /// The offscreen artwork check must sample the same cells even with
        /// a custom poster size, hidden labels, or a restored scroll offset.
        var desktopSnapshotLayout: (metrics: NuvioPosterMetrics, x: CGFloat, count: Int)? {
            guard let model, model.artwork.metrics.desktop else { return nil }
            return (model.artwork.metrics, model.padding - contentView.bounds.minX, model.artwork.items.count)
        }
        private var cells = [Int: Cell]()
        private var lastRange = 0..<0
        private var lastPlacement: CGSize?
        private var lastViewport: CGRect?
        private var lastVisibleRange: Range<Int>?
        private var needsPlacement = false
        private var restoring: CGFloat?
        private var previous: BrowseHorizontalScrollMemory.Sample?
        private var isPanning = false
        private var mousePan: NuvioShelfPan?
        private let revealMotion = HomeScrollReveal()
        private var panningVertically = false
        private var interactions = [Int: ForYouCardInteraction]()
        private var visibleIndices = Set<Int>()
        private var focusIndex: Int?
        private var hoverIndex: Int?
        private let cursor = HomeRowCursor()
        private var keys = [String]()
        private var pageIndex = 0
        private let edgeFade = CAGradientLayer()
        private var edges: BrowseRowViewport?

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            borderType = .noBorder
            drawsBackground = false
            automaticallyAdjustsContentInsets = false
            scrollerStyle = .overlay
            hasHorizontalScroller = false
            hasVerticalScroller = false
            verticalScrollElasticity = .none
            horizontalScrollElasticity = .automatic
            contentView.drawsBackground = false
            contentView.wantsLayer = true
            document.wantsLayer = true
            document.layerContentsRedrawPolicy = .onSetNeedsDisplay
            documentView = document
            artwork.setPageProximity(false)
            document.addSubview(artwork)
            artwork.layerContentsRedrawPolicy = .onSetNeedsDisplay
            artwork.changedRange = { [weak self] range in
                self?.render(range)
            }
            contentView.postsBoundsChangedNotifications = true
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(panned), name: NSView.boundsDidChangeNotification, object: contentView)
            center.addObserver(self, selector: #selector(willPan), name: NSScrollView.willStartLiveScrollNotification, object: self)
            center.addObserver(self, selector: #selector(didPan), name: NSScrollView.didEndLiveScrollNotification, object: self)
        }

        required init?(coder: NSCoder) { nil }

        func disconnect() {
            model?.preheat?.remove(self)
            NotificationCenter.default.removeObserver(self)
            model?.activity?.update(.idle, source: self)
            revealMotion.cancel()
            mousePan?.moving = nil
            mousePan?.install(nil)
            mousePan = nil
            clearInteractions()
            artwork.changedRange = nil
            artwork.disconnect()
            cells.removeAll()
            model = nil
        }

        func update(_ next: HomePosterLane) {
            let badgeChange = model?.membership !== next.membership || model?.showLibrary != next.showLibrary
            let reset = model?.id != next.id || model?.memory !== next.memory ||
                model?.controller !== next.controller || model?.activity !== next.activity
            let replace = reset || model?.artwork.items != next.artwork.items || model?.padding != next.padding ||
                model?.artwork.scale != next.artwork.scale || model?.artwork.revision != next.artwork.revision ||
                model?.artwork.metrics != next.artwork.metrics || model?.recommendations != next.recommendations
            if model?.preheat !== next.preheat {
                model?.preheat?.remove(self)
                next.preheat?.preheatTarget(self)
            }
            if replace || !next.active || next.artwork.covered { next.preheat?.invalidate(self) }
            if replace { clearInteractions() }
            else if !next.active || next.artwork.covered { next.controller.clearPointer() }
            if replace || !next.active || next.artwork.covered || next.artwork.reduceMotion {
                revealMotion.cancel()
            }
            if reset {
                previous = nil
                restoring = next.memory?.beginRestore() ?? 0
                pageIndex = next.memory?.restorePage(count: next.artwork.items.count) ?? 0
            }
            model = next
            if next.artwork.metrics.desktop && next.active && !next.artwork.covered {
                if mousePan == nil {
                    let pan = NuvioShelfPan()
                    pan.moving = { [weak self] active in self?.setPanning(active) }
                    mousePan = pan
                    pan.install(self)
                }
                mousePan?.activity = next.activity
                mousePan?.scale = next.artwork.metrics.scale
                mousePan?.reduced = next.artwork.reduceMotion
                if replace { mousePan?.stop() }
            } else if let mousePan {
                mousePan.moving = nil
                mousePan.install(nil)
                self.mousePan = nil
                isPanning = false
            }
            if replace {
                keys = next.artwork.items.map { "\(next.id)/\($0.homeShelfID)" }
                for cell in cells.values { cell.removeFromSuperview() }
                cells.removeAll(keepingCapacity: true)
                lastRange = 0..<0
                lastViewport = nil
                lastVisibleRange = nil
                needsPlacement = true
            }
            artwork.update(next.artwork)
            if needsPlacement { place() }
            prepareArtwork(next.controller.preparesArtwork)
            if !replace && badgeChange {
                for (position, cell) in cells where next.artwork.items.indices.contains(position) {
                    let item = next.artwork.items[position]
                    cell.setMarker(next.membership?.marker(for: item, showLibrary: next.showLibrary),
                                   animated: !next.artwork.reduceMotion && !next.artwork.covered)
                }
            }
            updateExposure()
        }

        override func layout() {
            super.layout()
            place()
        }
        private func place() {
            guard let model, contentSize.width > 0, contentSize.height > 0 else { return }
            guard needsPlacement || lastPlacement != contentSize else { return }
            lastPlacement = contentSize
            let width = contentSize.width
            let itemsWidth = max(0, CGFloat(model.artwork.items.count) * model.artwork.metrics.step - model.artwork.metrics.spacing)
            let end: CGFloat = model.artwork.metrics.desktop ? model.padding : (width + 76 < 1280 ? 32 : 48)
            let extent = CGSize(width: max(width, itemsWidth + model.padding + end), height: model.artwork.metrics.laneHeight)
            let region = CGRect(x: model.padding, y: model.artwork.metrics.top, width: itemsWidth, height: model.artwork.metrics.cellHeight)
            if document.frame.size != extent { document.setFrameSize(extent) }
            if artwork.frame != region { artwork.frame = region }
            needsPlacement = false
            if let x = restoring {
                restoring = nil
                contentView.scroll(to: CGPoint(x: max(0, min(x, extent.width - width)), y: 0))
                reflectScrolledClipView(contentView)
            }
            panned()
            // The clip can notify before the strip has its final frame.
            // Resolve the buffered cells at the restored horizontal offset.
            artwork.refreshGeometry()
            render(artwork.range)
        }
        func prepareArtwork(_ value: Bool) { artwork.setPageProximity(value) }

        func appendPreheatTargets(to targets: inout [PreheatTarget]) {
            guard let model, model.active, model.mounted, model.open != nil, !model.artwork.covered,
                  !isPanning, model.activity?.moving != true, model.presenter?.request == nil,
                  !isHiddenOrHasHiddenAncestor, let range = lastVisibleRange else { return }
            let clip = document.visibleRect
            guard !clip.isEmpty else { return }
            for index in range {
                guard let cell = cells[index] else { continue }
                let rect = cell.frame.intersection(clip)
                guard !rect.isEmpty else { continue }
                targets.append(PreheatTarget(id: keys[index], rect: document.convert(rect, to: nil)))
            }
        }

        func preheatDestination(for id: String) -> PreheatDestination? {
            guard let model, let index = lastVisibleRange?.first(where: { keys[$0] == id }) else { return nil }
            return .poster(model.artwork.items[index], diskOnly: model.artwork.diskOnly)
        }

        private func setPanning(_ value: Bool) {
            guard isPanning != value else { return }
            isPanning = value
            if value {
                model?.preheat?.invalidate(self)
                model?.controller.clearPointer()
            }
            else if model?.activity == nil { refreshPointer() }
        }
        @objc private func willPan() {
            model?.activity?.update(.interacting, source: self)
            revealMotion.cancel()
            setPanning(true)
        }
        @objc private func didPan() {
            setPanning(false)
            model?.activity?.update(.idle, source: self)
        }
        @objc private func panned() {
            guard !needsPlacement, let model else { return }
            let viewport = contentView.bounds
            guard viewport.width > 0, viewport != lastViewport else { return }
            lastViewport = viewport
            let latest = BrowseRowViewport(offset: viewport.minX, width: viewport.width, contentWidth: document.frame.width)
            if edges != latest || (!model.artwork.metrics.desktop && edgeFade.frame.size != bounds.size) { fade(latest) }
            let indices = HomeRowMeasurement.visibleRange(left: viewport.minX - model.padding,
                right: viewport.maxX - model.padding, count: keys.count, metrics: model.artwork.metrics)
            if indices != lastVisibleRange {
                lastVisibleRange = indices
                cursor.received(indices, in: keys)
            }
            updateExposure()
            if model.controller.inside, !isPanning { refreshPointer() }
            if let memory = model.memory, let sample = BrowseHorizontalScrollMemory.Sample(
                x: viewport.minX, leading: 0, trailing: 0, width: document.frame.width, viewport: viewport.width),
               sample != previous {
                let before = previous
                previous = sample
                if let x = memory.record(sample, previous: before, userInitiated: isPanning) {
                    contentView.scroll(to: CGPoint(x: x, y: 0))
                    reflectScrolledClipView(contentView)
                    return
                }
            }
        }
        private func render(_ range: Range<Int>) {
            guard let model else { return }
            let next = range.clamped(to: model.artwork.items.indices)
            guard next != lastRange else { return }
            lastRange = next
            for key in cells.keys where !next.contains(key) { cells.removeValue(forKey: key)?.removeFromSuperview() }
            for index in next where cells[index] == nil {
                let frame = CGRect(x: model.padding + model.artwork.metrics.step * CGFloat(index), y: model.artwork.metrics.top,
                                   width: model.artwork.metrics.size.width, height: model.artwork.metrics.cellHeight)
                let cell = Cell(frame: frame)
                let name = model.artwork.items[index].name
                cell.wantsLayer = true
                cell.layerContentsRedrawPolicy = .onSetNeedsDisplay
                cell.focusRingType = .none
                cell.setAccessibilityLabel(name)
                cell.configure(item: model.artwork.items[index], scale: model.artwork.scale, metrics: model.artwork.metrics)
                cell.setMarker(model.membership?.marker(for: model.artwork.items[index], showLibrary: model.showLibrary),
                               animated: false)
                cell.position = index
                cell.owner = self
                cell.setAccessibilityElement(true)
                cell.setAccessibilityRole(.button)
                document.addSubview(cell)
                cells[index] = cell
            }
            updateExposure()
        }
        fileprivate func select(_ index: Int, play: Bool, expected: MediaItem? = nil) {
            guard let model, model.active, model.mounted, model.artwork.items.indices.contains(index) else { return }
            let item = model.artwork.items[index]
            if let expected, expected.id != item.id || expected.type != item.type { return }
            if model.recommendations.indices.contains(index) { interactions[index]?.selected(item) }
            (play ? model.play ?? model.open : model.open)?(item)
        }

        // The mask belongs to the stationary viewport. A vertical pan
        // never recreates it or changes either edge.
        private func fade(_ value: BrowseRowViewport) {
            edges = value
            guard let layer, bounds.width > 0 else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            if model?.artwork.metrics.desktop == true || (!value.leading && !value.trailing) {
                if layer.mask != nil { layer.mask = nil }
                return
            }
            let ink = NSColor.black.cgColor
            let clear = NSColor.clear.cgColor
            edgeFade.frame = bounds
            edgeFade.startPoint = .init(x: 0, y: 0.5)
            edgeFade.endPoint = .init(x: 1, y: 0.5)
            edgeFade.colors = [value.leading ? clear : ink, ink, ink, value.trailing ? clear : ink]
            let width = max(60, bounds.width)
            edgeFade.locations = [0, NSNumber(value: 20 / Double(width)), NSNumber(value: 1 - 40 / Double(width)), 1]
            layer.mask = edgeFade
        }

        private func interaction(_ index: Int) -> ForYouCardInteraction {
            if let stored = interactions[index] { return stored }
            let created = ForYouCardInteraction()
            interactions[index] = created
            return created
        }

        private func clearInteractions() {
            guard let model else { return }
            model.activity?.setFocused(self, false)
            for (index, interaction) in interactions where model.artwork.items.indices.contains(index) {
                interaction.close(model.artwork.items[index])
            }
            interactions.removeAll()
            visibleIndices.removeAll()
            if let hoverIndex { model.artwork.effects.raise(hoverIndex, false) }
            if let focusIndex { model.artwork.effects.raise(focusIndex, false) }
            focusIndex = nil
            hoverIndex = nil
            model.controller.inside = false
            if model.controller.hover != nil { model.controller.hover = nil }
        }

        func updateExposure() {
            guard let model, !model.recommendations.isEmpty else { return }
            let clip = contentView.bounds.offsetBy(dx: -model.padding, dy: 0)
            let next: Set<Int>
            if model.active, model.controller.visible, model.artwork.revision != nil {
                next = Set(lastRange.filter {
                    let mid = CGFloat($0) * model.artwork.metrics.step + model.artwork.metrics.size.width / 2
                    return mid >= clip.minX && mid <= clip.maxX
                })
            } else { next = [] }
            guard next != visibleIndices else { return }
            for index in visibleIndices.symmetricDifference(next) where model.recommendations.indices.contains(index) {
                interaction(index).visibility(next.contains(index), active: model.active,
                    item: model.artwork.items[index], card: model.recommendations[index], row: model.id, slot: index)
            }
            visibleIndices = next
        }

        func refreshPointer() {
            guard let model, !isPanning, model.activity?.moving != true,
                  !model.artwork.metrics.desktop || !NuvioInputState.shared.keyboard,
                  let window, window.isKeyWindow, window.attachedSheet == nil,
                  !isHiddenOrHasHiddenAncestor else {
                self.model?.controller.clearPointer()
                return
            }
            let point = document.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            guard document.visibleRect.contains(point) else { model.controller.clearPointer(); return }
            track(CGPoint(x: point.x - contentView.bounds.minX, y: point.y - contentView.bounds.minY))
        }

        func track(_ point: CGPoint?) {
            guard let model else { return }
            let canHover = model.active && !model.artwork.covered && !isPanning &&
                model.activity?.moving != true && model.controller.nearby &&
                (!model.artwork.metrics.desktop || !NuvioInputState.shared.keyboard)
            let target = canHover ? point : nil
            model.controller.inside = target != nil
            guard target != nil || hoverIndex != nil || model.controller.hover != nil else { return }
            if target != nil { model.activity?.claimPointer(model.controller) }
            let local = target.map { $0.x + contentView.bounds.minX - model.padding } ?? -1
            let metrics = model.artwork.metrics
            let active: Int? = target.flatMap { metrics.hitIndex(at: $0, viewport: contentView.bounds,
                padding: model.padding, count: model.artwork.items.count) }.flatMap { cells[$0] == nil ? nil : $0 }
            let x = CGFloat(active ?? 0) * metrics.step
            if hoverIndex != active {
                if let old = hoverIndex {
                    model.artwork.effects.lean(old, nil)
                    model.artwork.effects.raise(old, !metrics.desktop && focusIndex == old && canHover,
                                                animated: canHover)
                    interactions[old]?.hover(false, item: model.artwork.items[old])
                }
                hoverIndex = active
                if let active {
                    model.artwork.effects.raise(active, true)
                    interaction(active).hover(true, item: model.artwork.items[active])
                }
            }
            if let active, let target {
                let position = CGPoint(x: local - x, y: target.y - model.artwork.metrics.top)
                model.artwork.effects.lean(active, position.y <= model.artwork.metrics.size.height ? position : nil)
            }
            let overlay = target.flatMap { _ in
                edges.map { Hover(index: active, x: x + model.padding - contentView.bounds.minX, edges: $0) }
            }
            if model.controller.hover != overlay { model.controller.hover = overlay }
        }

        func page(_ direction: Int) {
            if let model, let mousePan, mousePan.page(direction, leading: model.padding, trailing: model.padding) { return }
            guard let index = cursor.page(in: keys, from: pageIndex, direction: direction) else { return }
            reveal(index, animated: true)
        }

        private func reveal(_ index: Int, animated: Bool) {
            guard let model, keys.indices.contains(index) else { return }
            pageIndex = index
            model.memory?.recordPage(index)
            let origin = index == 0 ? 0 : model.padding + CGFloat(index) * model.artwork.metrics.step
            let target = NSPoint(x: max(0, min(origin, document.bounds.width - contentView.bounds.width)), y: 0)
            mousePan?.stop()
            revealMotion.move(self, to: target, activity: model.activity,
                              duration: animated && !model.artwork.reduceMotion ? 0.22 : 0)
        }

        func focus(_ index: Int) -> Bool {
            guard let model, model.active, let window, keys.indices.contains(index) else { return false }
            if cells[index] == nil || !cursor.visible.contains(keys[index]) { reveal(index, animated: false) }
            guard let cell = cells[index] else { return false }
            return window.makeFirstResponder(cell)
        }

        fileprivate func focusChanged(_ index: Int, active: Bool) {
            guard let model else { return }
            if active {
                focusIndex = index
                model.activity?.page?.reveal(model.id, animated: !model.artwork.reduceMotion)
            } else if focusIndex == index { focusIndex = nil }
            model.activity?.setFocused(self, focusIndex != nil)
            let stationary = model.activity?.moving != true
            model.artwork.effects.raise(index, stationary && ((!model.artwork.metrics.desktop && active) || hoverIndex == index),
                                        animated: stationary)
        }

        func refreshFocusLift() {
            guard let model, !model.artwork.metrics.desktop, let focusIndex else { return }
            let stationary = model.activity?.moving != true
            model.artwork.effects.raise(focusIndex, stationary && model.active, animated: stationary)
        }

        fileprivate func key(_ keyCode: UInt16, at index: Int) -> Bool {
            guard let model, model.active, keys.indices.contains(index) else { return false }
            switch keyCode {
            case 36, 76: select(index, play: false)
            case 49: select(index, play: true)
            case 123, 124:
                if let next = cursor.neighbor(in: keys, from: index, direction: keyCode == 123 ? -1 : 1) {
                    _ = focus(next)
                }
            case 125, 126:
                guard let activity = model.activity else { return false }
                activity.moveRequests.send((keys[index], keyCode == 125 ? 1 : -1))
            default: return false
            }
            return true
        }

        fileprivate func options(for index: Int, from cell: NSView, keyboard: Bool) -> Bool {
            guard let model, model.active, !model.artwork.covered, let presenter = model.presenter,
                  model.artwork.metrics.desktop, model.artwork.items.indices.contains(index),
                  cells[index] === cell, presenter.request == nil else { return false }
            let metrics = model.artwork.metrics
            let request = NuvioPosterOptions.poster(model.artwork.items[index],
                                                    landscape: metrics.size.width > metrics.size.height,
                                                    diskOnly: model.recommendations.indices.contains(index))
            let opened = presenter.present(request, from: cell, size: metrics.size, radius: metrics.radius)
            if opened {
                NuvioInputState.shared.setKeyboard(keyboard)
                track(nil)
            }
            return opened
        }

        fileprivate func actions(for index: Int) -> NSMenu? {
            guard let model, model.active, model.artwork.items.indices.contains(index) else { return nil }
            let item = model.artwork.items[index]
            let menu = NSMenu()
            func action(_ title: String, _ body: @escaping @MainActor (Scroller) -> Void) {
                let entry = Entry(title: title, action: #selector(Entry.trigger), keyEquivalent: "")
                entry.target = entry
                entry.run = { [weak self] in
                    guard let self, let current = self.model, current.active, current.artwork.revision == model.artwork.revision,
                          current.artwork.items.indices.contains(index), current.artwork.items[index] == item else { return }
                    body(self)
                }
                menu.addItem(entry)
            }
            action("Play") { $0.select(index, play: true) }
            action("Details") { $0.select(index, play: false) }
            if model.recommendations.indices.contains(index) {
                menu.addItem(.separator())
                for (label, value) in ForYouFeedbackMenu.options {
                    action(label) { $0.interaction(index).feedback(value, item: item) }
                }
            }
            action("Mark watched") { _ in
                WatchHistory.shared.setWatched(true, itemID: item.id, mediaType: item.type, title: item.name, poster: item.poster)
            }
            let saved = LibraryStore.shared.isSaved(id: item.id, type: item.type.rawValue)
            action(saved ? "Remove from library" : "Add to library") { _ in _ = LibraryStore.shared.toggle(item) }
            return menu
        }
        private final class Entry: NSMenuItem {
            var run: (@MainActor () -> Void)?
            @MainActor @objc func trigger() { run?() }
        }

        override func scrollWheel(with event: NSEvent) {
            let begins = event.phase.contains(.began) || (event.phase.isEmpty && event.momentumPhase.isEmpty)
            if begins {
                panningVertically = abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX)
            }
            if panningVertically, let vertical = superview?.enclosingScrollView {
                vertical.scrollWheel(with: event)
            } else {
                model?.activity?.scrollWheel(event)
                if begins { mousePan?.stop() }
                super.scrollWheel(with: event)
            }
        }

        override func mouseDragged(with event: NSEvent) {
            model?.activity?.directInput()
            super.mouseDragged(with: event)
        }
    }

    private final class Cell: NSView, NuvioFocusedCell {
        var position = 0
        weak var owner: Scroller?
        private var pressed = false
        private let ring = CAGradientLayer()
        private var markerLayer: CALayer?
        private var marker: NuvioPosterMarker?
        private var metrics = NuvioPosterMetrics.legacy
        override var isFlipped: Bool { true }
        override var wantsUpdateLayer: Bool { true }
        override func updateLayer() {}
        override var acceptsFirstResponder: Bool { true }
        override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            let offset = metrics.desktop ? 3 * metrics.scale : 3.5
            let stroke = metrics.desktop ? 3 * metrics.scale : 2
            let bounds = CGRect(origin: .zero, size: metrics.size)
            ring.frame = bounds.insetBy(dx: -offset - stroke, dy: -offset - stroke)
            let shape = CAShapeLayer()
            shape.frame = ring.bounds
            let rect = ring.bounds.insetBy(dx: stroke, dy: stroke)
            shape.path = CGPath(roundedRect: rect, cornerWidth: metrics.radius + offset,
                                cornerHeight: metrics.radius + offset, transform: nil)
            shape.fillColor = nil
            shape.strokeColor = NSColor.white.cgColor
            shape.lineWidth = stroke
            let gradient = Theme.palette.accentGradient
            let colors = metrics.desktop && gradient.count > 1 ? gradient : [Theme.focusRing, Theme.focusRing]
            ring.colors = colors.map { NSColor($0).cgColor }
            ring.startPoint = CGPoint(x: 0, y: 0.5)
            ring.endPoint = CGPoint(x: 1, y: 0.5)
            ring.mask = shape
            if metrics.desktop { NuvioInputState.shared.focus(self) }
            else { showKeyboardRing(true) }
            owner?.focusChanged(position, active: true)
            return true
        }
        func showKeyboardRing(_ enabled: Bool) {
            if enabled && ring.superlayer == nil { layer?.addSublayer(ring) }
            if !enabled { ring.removeFromSuperlayer() }
        }
        override func resignFirstResponder() -> Bool {
            guard super.resignFirstResponder() else { return false }
            if metrics.desktop { NuvioInputState.shared.blur(self) }
            showKeyboardRing(false)
            owner?.focusChanged(position, active: false)
            return true
        }
        override func keyDown(with event: NSEvent) {
            if NuvioOptionAnchor.isKeyboardOptions(code: event.keyCode, flags: event.modifierFlags),
               owner?.options(for: position, from: self, keyboard: true) == true { return }
            if !event.modifierFlags.intersection([.command, .option, .control]).isEmpty ||
                owner?.key(event.keyCode, at: position) != true { super.keyDown(with: event) }
        }
        override func menu(for event: NSEvent) -> NSMenu? { owner?.actions(for: position) }
        override func rightMouseDown(with event: NSEvent) {
            if !event.modifierFlags.contains(.option),
               owner?.options(for: position, from: self, keyboard: false) == true { return }
            super.rightMouseDown(with: event)
        }
        override func mouseDown(with event: NSEvent) {
            pressed = !event.modifierFlags.contains(.control)
            if !pressed && !event.modifierFlags.contains(.option) {
                _ = owner?.options(for: position, from: self, keyboard: false)
            }
        }
        override func mouseUp(with event: NSEvent) {
            defer { pressed = false }
            if pressed, bounds.contains(convert(event.locationInWindow, from: nil)) { owner?.select(position, play: false) }
        }
        override func accessibilityPerformPress() -> Bool {
            guard let owner else { return false }
            owner.select(position, play: false)
            return true
        }
        func setMarker(_ value: NuvioPosterMarker?, animated: Bool) {
            guard metrics.desktop, marker != value else { return }
            marker = value
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            if let old = markerLayer {
                if animated {
                    let fade = CABasicAnimation(keyPath: "opacity")
                    fade.duration = 0.22
                    fade.fromValue = 1
                    fade.toValue = 0
                    old.opacity = 0
                    CATransaction.setCompletionBlock { old.removeFromSuperlayer() }
                    old.add(fade, forKey: "dismiss")
                } else { old.removeFromSuperlayer() }
                markerLayer = nil
            }
            setAccessibilityHelp(value?.title)
            guard let value else { return }
            let dp = metrics.scale
            let badge = CAGradientLayer()
            badge.frame = CGRect(x: bounds.width - 26 * dp, y: 6 * dp, width: 20 * dp, height: 20 * dp)
            badge.cornerRadius = 10 * dp
            let palette = Theme.palette
            let colors = palette.accentGradient.count > 1 ? palette.accentGradient : [palette.secondary, palette.secondary]
            badge.colors = colors.map { NSColor($0).cgColor }
            badge.startPoint = CGPoint(x: 0, y: 0.5)
            badge.endPoint = CGPoint(x: 1, y: 0.5)
            let icon = CAShapeLayer()
            let path = CGMutablePath()
            if value == .watched {
                path.move(to: CGPoint(x: 5.5 * dp, y: 10 * dp))
                path.addLine(to: CGPoint(x: 9 * dp, y: 13.5 * dp))
                path.addLine(to: CGPoint(x: 15 * dp, y: 7 * dp))
                icon.fillColor = nil
                icon.strokeColor = NSColor(palette.onSecondary).cgColor
                icon.lineWidth = 1.45 * dp
            } else {
                path.move(to: CGPoint(x: 6.5 * dp, y: 5.5 * dp))
                path.addLine(to: CGPoint(x: 13.5 * dp, y: 5.5 * dp))
                path.addLine(to: CGPoint(x: 13.5 * dp, y: 14.5 * dp))
                path.addLine(to: CGPoint(x: 10 * dp, y: 12.5 * dp))
                path.addLine(to: CGPoint(x: 6.5 * dp, y: 14.5 * dp))
                path.closeSubpath()
                icon.fillColor = NSColor(palette.onSecondary).cgColor
            }
            icon.path = path
            badge.addSublayer(icon)
            layer?.addSublayer(badge)
            markerLayer = badge
            if animated {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0
                fade.toValue = 1
                fade.duration = 0.22
                badge.add(fade, forKey: "appear")
            }
        }

        func configure(item: MediaItem, scale: CGFloat, metrics: NuvioPosterMetrics) {
            self.metrics = metrics
            clipsToBounds = false
            guard metrics.labels else { return }
            if metrics.desktop {
                let dp = metrics.scale
                func label(_ value: String, y: CGFloat, attributes: [NSAttributedString.Key: Any]) {
                    let text = CATextLayer()
                    text.frame = CGRect(x: 0, y: metrics.size.height + y * dp, width: bounds.width, height: 20 * dp)
                    text.alignmentMode = .left
                    text.contentsScale = scale
                    text.truncationMode = .end
                    text.string = NSAttributedString(string: value, attributes: attributes)
                    layer?.addSublayer(text)
                }
                let size = 14 * 1.08 * dp
                let font = NSFont(name: JBSWeight.regular.postScriptName, size: size) ?? NSFont.systemFont(ofSize: size)
                label(item.name, y: 6, attributes: [.font: font, .foregroundColor: NSColor(Theme.ink)])
                if metrics.detail, let line = homeFormatRelease(item.releaseInfo, year: item.year) {
                    label(line, y: 32, attributes: NuvioHomeType.year.attributes(scale: dp, color: NSColor(Theme.ink3)))
                }
                return
            }
            let text = CATextLayer()
            text.frame = CGRect(x: 0, y: metrics.size.height + 8, width: bounds.width, height: 18)
            text.alignmentMode = .left
            text.contentsScale = scale
            let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
            let attr: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(Theme.ink)]
            var title = item.name
            if (title as NSString).size(withAttributes: attr).width > bounds.width {
                var hi = min(96, title.count), lo = 0
                while lo < hi {
                    let mid = (lo + hi + 1) / 2
                    let sample = String(title.prefix(mid)) + "…"
                    if (sample as NSString).size(withAttributes: attr).width > bounds.width { hi = mid - 1 }
                    else { lo = mid }
                }
                title = String(title.prefix(lo)) + "…"
            }
            text.string = NSAttributedString(string: title, attributes: attr)
            layer?.addSublayer(text)
        }
    }
}

/// Expensive glass and trailer content only exist at a pointer or focus target.
struct HomeShelfShuffle: View {
    let title: String
    let action: () -> Void
    @FocusState private var focused: Bool
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "shuffle")
                .font(.system(size: 12.8))
                .foregroundStyle(Theme.ink2)
                .frame(width: 32, height: 32)
                .contentShape(Circle())
                .background {
                    if hover || focused {
                        Color.clear.fGlass(Circle(), style: .clear, interactive: true)
                    }
                }
        }
        .buttonStyle(.plain)
        .focused($focused)
        .focusEffectDisabled()
        .fFocusRing(Circle(), isFocused: focused)
        .onHomeHover { if hover != $0 { hover = $0 } }
        .accessibilityLabel("Shuffle \(title)")
    }
}

struct HomePosterOverlay: View {
    let controller: HomePosterLane.Controller
    let items: [MediaItem]
    let previews: PosterHoverPreferences?
    let scale: CGFloat
    var metrics: NuvioPosterMetrics = .legacy

    var body: some View {
        if let hover = controller.hover {
            ZStack(alignment: .topLeading) {
                if let index = hover.index, items.indices.contains(index), let previews, previews.enabled {
                    Color.clear
                        .frame(width: metrics.size.width, height: metrics.size.height)
                        .posterPreview(item: items[index], hovered: true, preferences: previews,
                                       profile: Settings.shared.activeProfileID,
                                       onOpen: { [item = items[index]] in controller.open(index, expected: item) })
                        .clipShape(RoundedRectangle(cornerRadius: metrics.radius, style: metrics.desktop ? .circular : .continuous))
                        .scaleEffect(scale)
                        .offset(x: hover.x, y: metrics.top)
                        .allowsHitTesting(false)
                }
                HStack {
                    if hover.edges.leading {
                        if metrics.desktop { NuvioShelfArrow(next: false, scale: metrics.scale) { controller.page(-1) } }
                        else {
                            Droplet(icon: "chevron.left", size: 32, accessibilityTitle: "Previous titles") {
                                controller.page(-1)
                            }.padding(.leading, 4)
                        }
                    }
                    Spacer(minLength: 0)
                    if hover.edges.trailing {
                        if metrics.desktop { NuvioShelfArrow(next: true, scale: metrics.scale) { controller.page(1) } }
                        else {
                            Droplet(icon: "chevron.right", size: 32, accessibilityTitle: "Next titles") {
                                controller.page(1)
                            }.padding(.trailing, 8)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .onChange(of: metrics.desktop && NuvioInputState.shared.keyboard) { _, keyboard in
                if keyboard { controller.clearPointer() }
            }
        }
    }
}
