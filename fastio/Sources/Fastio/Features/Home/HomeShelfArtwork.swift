import AppKit
import QuartzCore
import SwiftUI

/// Only a pending tile keeps its operation. A covered result pane retains
/// completed layers, suspends unfinished requests and retries those on return.
@MainActor final class HomeShelfImageWork {
    private var operation: (@MainActor () async -> Bool)?
    private(set) var task: Task<Void, Never>?

    init(_ operation: @escaping @MainActor () async -> Bool) { self.operation = operation }

    func pause() {
        task?.cancel()
        task = nil
    }

    func resume() {
        guard task == nil, let operation else { return }
        task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let done = await operation()
            guard !Task.isCancelled, let self else { return }
            if done { self.operation = nil }
            self.task = nil
        }
    }

    var finished: Bool { operation == nil }
    var running: Bool { task != nil }
}

/// An ordinary Home shelf draws its stills in one backing
/// view. The keyboard targets, gestures, menus and scroll view stay in SwiftUI.
struct HomeShelfArtwork: NSViewRepresentable {
    let items: [MediaItem]
    let revision: UInt64?
    let scale: CGFloat
    let reduceMotion: Bool
    let diskOnly: Bool
    let effects: Effects
    let onAnimated: @MainActor () -> Void
    var metrics: NuvioPosterMetrics = .legacy
    var covered = false
    static let size = CGSize(width: HomeShelfGeometry.posterWidth,
                             height: (HomeShelfGeometry.posterWidth / PosterShape.poster.aspect).rounded())
    static let stride = HomeShelfGeometry.posterWidth + 18

    /// Pointer changes go straight to the relevant layer. Nothing publishes
    /// a per-pixel position to the row, the page, or other cards.
    @MainActor final class Effects {
        fileprivate weak var strip: Strip?
        fileprivate private(set) var raised = Set<Int>()
        var scale: CGFloat {
            guard let strip, strip.motionEnabled else { return 1 }
            return strip.metrics.hoverScale
        }

        func raise(_ index: Int, _ value: Bool, animated: Bool = true) {
            if value {
                guard raised.insert(index).inserted else { return }
            } else {
                guard raised.remove(index) != nil else { return }
            }
            strip?.highlight(index, value, animated: animated)
        }

        func lean(_ index: Int, _ point: CGPoint?) {
            guard raised.contains(index) else { return }
            strip?.lean(index, point)
        }
    }

    static func supports(_ style: PosterCustomization) -> Bool {
        style.shape == .poster && style.artSource == .tmdb && style.templateRevision == nil &&
        style.labels == .always && style.badgeSource == .none && style.cardDepth?.applies(.posters) != true
    }

    static func range(_ rect: CGRect, count: Int) -> Range<Int> {
        bufferedRange(rect, count: count, stride: stride)
    }

    static func bufferedRange(_ rect: CGRect, count: Int, stride: CGFloat) -> Range<Int> {
        guard stride > 0, stride.isFinite, rect.width > 0, rect.minX.isFinite, rect.maxX.isFinite, count > 0 else { return 0..<0 }
        let lower = max(0, min(CGFloat(count), floor(rect.minX / stride) - 1))
        let upper = max(lower, min(CGFloat(count), ceil(rect.maxX / stride) + 1))
        return Int(lower)..<Int(upper)
    }

    static func isNear(viewport: CGRect, height: CGFloat, lead: CGFloat) -> Bool {
        guard height > 0, viewport.height > 0 else { return false }
        return viewport.maxY >= -lead && viewport.minY <= height + lead
    }

    func makeNSView(context: Context) -> Strip { Strip(frame: .zero) }
    func updateNSView(_ view: Strip, context: Context) { view.update(self) }
    static func dismantleNSView(_ view: Strip, coordinator: ()) { view.disconnect() }

    final class Strip: NSView {
        private var source: HomeShelfArtwork?
        private var tiles: [Int: Tile] = [:]
        private weak var clip: NSClipView?
        private weak var pageClip: NSClipView?
        // Native Home lanes get vertical crossings from HomeViewport. Other
        // callers still resolve a containing page from the view hierarchy.
        private var pageProximity: Bool?
        private(set) var range = 0..<0
        var changedRange: ((Range<Int>) -> Void)?
        /// Only read by the isolated scroll probe. A painted placeholder
        /// or fallback must never count as an available poster.
        func containsImage(at position: Int) -> Bool { tiles[position]?.hasPicture == true }
        var metrics: NuvioPosterMetrics { source?.metrics ?? .legacy }
        fileprivate var motionEnabled: Bool { source?.reduceMotion == false }

        fileprivate func highlight(_ index: Int, _ raised: Bool, animated: Bool = true) {
            tiles[index]?.setRaised(raised, animated: animated && motionEnabled)
        }

        fileprivate func lean(_ index: Int, _ point: CGPoint?) {
            if motionEnabled && !metrics.desktop { tiles[index]?.lean(point) }
        }

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            clipsToBounds = false
            setAccessibilityElement(false)
        }
        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            connect()
            if window == nil { clear() } else { synchronize() }
        }

        override func layout() {
            super.layout()
            refreshGeometry()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            refreshGeometry()
        }

        func refreshGeometry() {
            connect()
            synchronize()
        }

        private func connect() {
            let next = window == nil ? nil : enclosingScrollView?.contentView
            let page = pageProximity == nil ? next?.enclosingScrollView?.superview?.enclosingScrollView?.contentView : nil
            guard next !== clip || page !== pageClip else { return }
            NotificationCenter.default.removeObserver(self)
            clip = next
            pageClip = page
            for observed in [next, page].compactMap({ $0 }) {
                observed.postsBoundsChangedNotifications = true
                NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
                    name: NSView.boundsDidChangeNotification, object: observed)
            }
        }

        @objc private func scrolled() { synchronize() }

        func disconnect() {
            NotificationCenter.default.removeObserver(self)
            clip = nil
            pageClip = nil
            if source?.effects.strip === self { source?.effects.strip = nil }
            source = nil
            clear()
        }

        private func clear() {
            guard !tiles.isEmpty || !range.isEmpty else { return }
            tiles.values.forEach { $0.remove() }
            tiles.removeAll()
            range = 0..<0
            changedRange?(range)
        }

        func update(_ next: HomeShelfArtwork) {
            let old = source
            if old?.effects !== next.effects && old?.effects.strip === self { old?.effects.strip = nil }
            next.effects.strip = self
            source = next
            if old?.revision != next.revision || old?.scale != next.scale || old?.items != next.items ||
                old?.diskOnly != next.diskOnly || old?.metrics != next.metrics {
                clear()
                synchronize()
            } else if old?.covered != next.covered {
                if next.covered {
                    for tile in tiles.values { tile.work?.pause() }
                } else if pageProximity != false {
                    synchronize()
                    for tile in tiles.values { tile.work?.resume() }
                }
            }
            if old?.reduceMotion != next.reduceMotion {
                for index in next.effects.raised { highlight(index, true) }
            }
        }

        /// Keep already painted cells in the outer retention band. Only
        /// unfinished reads pause, so a short reversal reuses the same layers.
        func setPageProximity(_ near: Bool) {
            guard pageProximity != near else {
                // Re-activation can keep the same proximity after the first
                // attempt ran with no window, clip or usable frame.
                if near && range.isEmpty { refreshGeometry() }
                return
            }
            pageProximity = near
            if near, source?.covered == false {
                synchronize()
                for tile in tiles.values { tile.work?.resume() }
            } else {
                for tile in tiles.values { tile.work?.pause() }
            }
        }

        private func synchronize() {
            guard pageProximity != false, window != nil, let source, !source.covered, let revision = source.revision,
                  let layer, !bounds.isEmpty, let clip, !clip.bounds.isEmpty else { return }
            if let pageClip {
                let viewport = convert(pageClip.bounds, from: pageClip)
                let band = HomeShelfWindow.artwork
                if !HomeShelfArtwork.isNear(viewport: viewport, height: bounds.height,
                                            lead: range.isEmpty ? band.lead : band.outer) {
                    if !range.isEmpty { clear() }
                    return
                }
            }
            let rect = convert(clip.bounds, from: clip)
            let next = HomeShelfArtwork.bufferedRange(rect, count: source.items.count, stride: source.metrics.step)
            guard next != range else { return }
            range = next
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            for index in tiles.keys where !next.contains(index) { tiles.removeValue(forKey: index)?.remove() }
            for index in next where tiles[index] == nil {
                let tile = Tile(source.items[index], index: index, scale: source.scale, revision: revision,
                                diskOnly: source.diskOnly, reduceMotion: source.reduceMotion, metrics: source.metrics,
                                onAnimated: source.onAnimated)
                tiles[index] = tile
                layer.addSublayer(tile.base)
                if source.effects.raised.contains(index) { highlight(index, true) }
            }
            changedRange?(range)
        }
    }

    @MainActor private final class Tile {
        let base = CALayer()
        private let art = CALayer()
        private let picture = CALayer()
        var hasPicture: Bool { picture.contents != nil }
        private var glare: CAGradientLayer?
        private(set) var work: HomeShelfImageWork?
        private let metrics: NuvioPosterMetrics

        init(_ item: MediaItem, index: Int, scale: CGFloat, revision: UInt64, diskOnly: Bool,
             reduceMotion: Bool, metrics: NuvioPosterMetrics, onAnimated: @escaping @MainActor () -> Void) {
            self.metrics = metrics
            let size = metrics.size
            let radius = metrics.radius
            base.frame = CGRect(x: CGFloat(index) * metrics.step, y: 0, width: size.width, height: size.height)
            let bounds = CGRect(origin: .zero, size: size)
            art.frame = bounds
            art.shadowColor = NSColor.black.cgColor
            art.shadowOpacity = metrics.desktop ? 0 : 0.22
            art.shadowRadius = 7
            art.shadowOffset = CGSize(width: 0, height: 4)
            art.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
            base.addSublayer(art)
            picture.frame = bounds
            picture.masksToBounds = true
            picture.cornerRadius = radius
            picture.cornerCurve = metrics.desktop ? .circular : .continuous
            picture.backgroundColor = NSColor(Theme.backgroundElevated).cgColor
            picture.contentsGravity = .resizeAspectFill
            picture.contentsScale = scale
            picture.borderColor = NSColor.white.withAlphaComponent(0.075).cgColor
            picture.borderWidth = metrics.desktop ? 0 : 1
            art.addSublayer(picture)
            guard let url = (item.poster ?? (diskOnly ? nil : item.background)).flatMap(URL.init(string:)) else {
                fallback(item.name, scale: scale)
                return
            }
            let title = item.name
            work = HomeShelfImageWork { [weak self] in
                let start = ContinuousClock.now
                let box = if diskOnly {
                    await ImagePipeline.shared.diskArtwork(for: url, targetSize: size, scale: scale)
                } else {
                    await ImagePipeline.shared.imageBox(for: url, targetSize: size, scale: scale)
                }
                guard !Task.isCancelled, let self, !ArtworkVisibility.shared.suspended,
                      revision == ArtworkVisibility.shared.profileRevision else { return false }
                if box?.animation != nil { onAnimated(); return true }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                if let box {
                    self.picture.contents = box.image
                    if !reduceMotion, !ArtworkVisibility.shared.offscreenHost,
                       ContinuousClock.now - start > .milliseconds(80) {
                        let fade = CABasicAnimation(keyPath: "opacity")
                        fade.fromValue = 0
                        fade.toValue = 1
                        fade.duration = 0.2
                        self.picture.add(fade, forKey: "arrival")
                    }
                } else { self.fallback(title, scale: scale) }
                CATransaction.commit()
                return true
            }
            work?.resume()
        }

        private static func label(_ value: String, scale: CGFloat) -> CATextLayer {
            let text = CATextLayer()
            text.contentsScale = scale
            text.string = NSAttributedString(string: value,
                attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                             .foregroundColor: NSColor(Theme.ink)])
            text.truncationMode = .end
            return text
        }

        private func fallback(_ name: String, scale: CGFloat) {
            let text = Self.label(name, scale: scale)
            text.frame = CGRect(x: 10, y: (metrics.size.height - 52) / 2, width: metrics.size.width - 20, height: 52)
            text.isWrapped = true
            text.alignmentMode = .center
            picture.addSublayer(text)
        }

        func setRaised(_ raised: Bool, animated: Bool) {
            glare?.removeFromSuperlayer()
            glare = nil
            if metrics.desktop {
                let target = raised && animated ? metrics.hoverScale : 1
                let from = art.presentation()?.value(forKeyPath: "transform.scale") as? NSNumber
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                art.removeAnimation(forKey: "desktop-hover")
                art.transform = CATransform3DMakeScale(target, target, 1)
                base.zPosition = raised ? 1 : 0
                if animated {
                    let spring = CASpringAnimation(keyPath: "transform.scale")
                    spring.fromValue = from ?? NSNumber(value: raised ? 1 : Double(metrics.hoverScale))
                    spring.toValue = target
                    spring.mass = 1
                    spring.stiffness = 400
                    spring.damping = 40
                    spring.duration = spring.settlingDuration
                    art.add(spring, forKey: "desktop-hover")
                }
                CATransaction.commit()
                return
            }
            CATransaction.begin()
            CATransaction.setDisableActions(!animated)
            if !animated { art.removeAllAnimations() }
            CATransaction.setAnimationDuration(0.16)
            let s: CGFloat = raised && animated ? 1.035 : 1
            art.transform = CATransform3DMakeScale(s, s, 1)
            art.shadowOpacity = raised ? 0.5 : 0.22
            art.shadowRadius = raised ? 22 : 7
            art.shadowOffset = CGSize(width: 0, height: raised ? 14 : 4)
            CATransaction.commit()
        }

        func lean(_ position: CGPoint?) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            guard let position else {
                glare?.removeFromSuperlayer()
                glare = nil
                art.transform = CATransform3DMakeScale(1.035, 1.035, 1)
                return
            }
            let x = min(1, max(0, position.x / art.bounds.width))
            let y = min(1, max(0, position.y / art.bounds.height))
            let limit = CGFloat.pi / 60
            var transform = CATransform3DIdentity
            transform.m34 = -0.6 / art.bounds.height
            transform = CATransform3DRotate(transform, (1 - y * 2) * limit, 1, 0, 0)
            transform = CATransform3DRotate(transform, (x * 2 - 1) * limit, 0, 1, 0)
            art.transform = CATransform3DScale(transform, 1.035, 1.035, 1)
            let light = glare ?? CAGradientLayer()
            if glare == nil {
                light.type = .radial
                light.colors = [NSColor.white.withAlphaComponent(0.22).cgColor, NSColor.clear.cgColor]
                light.frame = picture.bounds
                picture.addSublayer(light)
                glare = light
            }
            light.startPoint = CGPoint(x: x, y: y)
            light.endPoint = CGPoint(x: x + 0.8 * art.bounds.height / art.bounds.width, y: y + 0.8)
        }

        func remove() {
            work?.pause()
            base.removeFromSuperlayer()
        }
    }
}
