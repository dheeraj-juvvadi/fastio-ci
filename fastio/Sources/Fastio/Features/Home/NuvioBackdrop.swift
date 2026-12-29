// Nuvio Desktop 0.1.44-beta HeroArtwork.kt and HomeBackdrop.kt, GPL-3.0.
// SwiftUI / Core Animation adaptation by Fastio, 2026-12-21. See Notices/NuvioDesktop.
import AppKit
import Observation
import QuartzCore
import SwiftUI

/// The desktop image extends under the first row. The foreground scrolls with
/// the document. Only the backing layer follows the parallax and fade curves.
struct NuvioHeroLayout: Equatable, Sendable {
    let width: CGFloat
    let scale: CGFloat
    let heroHeight: CGFloat
    let backdropHeight: CGFloat
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat
    let contentWidth: CGFloat
    let motion: CGFloat
    let detail: Bool

    init(width: CGFloat, height: CGFloat, rail: CGFloat, detailHeight: CGFloat? = nil, desktopScale: CGFloat? = nil) {
        detail = detailHeight != nil
        self.width = max(1, width)
        let density = desktopScale ?? NuvioDesktop.scale(width: width + rail, height: height)
        scale = density
        let pageWidth = max(1, width / density)
        let wide = height > 0 ? min(1, max(0, (width / height - 16.0 / 9) / (16.0 / 9))) : 0
        let baseline = min(640, max(460, pageWidth * 0.56)) * density
        heroHeight = detailHeight ?? (baseline + max(0, height - baseline) * wide)
        backdropHeight = max(height, heroHeight)
        let start = Self.inset(pageWidth)
        horizontalPadding = (start + (120 - start) * wide) * density
        verticalPadding = (40 + 152 * wide) * density
        contentWidth = min(760 * density, max(1, (width - horizontalPadding - 32 * density) * 0.58))
        motion = 1 - wide
    }

    func detailOpacity(at offset: CGFloat) -> Float {
        1 - 0.86 * Float(min(1, max(0, offset / max(1, heroHeight * 0.75))))
    }

    /// A fixed Details backdrop must compensate for the entire scroll,
    /// including overscroll. Home can stop updating after its art fades.
    func artworkOffset(_ offset: CGFloat, cinematic: Bool) -> CGFloat {
        detail && !cinematic ? offset : min(heroHeight, offset)
    }

    func imageSize(rail: CGFloat) -> CGSize {
        CGSize(width: min(1920, max(1, width + rail)), height: backdropHeight)
    }

    static func inset(_ width: CGFloat) -> CGFloat {
        if width >= 1440 { return 32 }
        if width >= 1024 { return 28 }
        if width >= 768 { return 24 }
        return 16
    }

    func parallax(_ offset: CGFloat, screenScale: CGFloat) -> (translation: CGFloat, scale: CGFloat, alpha: Float) {
        let progress = max(0, min(1, offset / heroHeight))
        let scaleDelta = min(0.3, abs(offset) * screenScale * (offset < 0 ? 0.002 : 0.0001))
        return (offset * 0.38 * motion, 1 + scaleDelta * motion, 1 - Float(progress * progress))
    }
}

struct NuvioBackdropTintKey: PreferenceKey {
    static let defaultValue: Color? = nil
    static func reduce(value: inout Color?, nextValue: () -> Color?) { value = nextValue() ?? value }
}

/// A selection changes the requested image, never the identity of the
/// painting surface. Keep one decoded frame across an in-profile miss.
/// A→B→A also invalidates B when A was already on screen and needs no read.
@MainActor @Observable
final class HomeHeroArtwork {
    struct Job: Equatable {
        let request: DirectArtworkRequest
        let mode: MetaBackgroundMode
        var ambientOnly = false
    }

    struct Frame {
        let job: Job
        let image: CGImage
        let prepared: NuvioBackdropSample
    }

    @ObservationIgnored private var generation: UInt64 = 0
    private var displayed: Frame?

    func visible(for request: DirectArtworkRequest?) -> Frame? {
        guard let displayed, displayed.job.request.canDissolve(into: request) else { return nil }
        return displayed
    }

    func release() {
        generation &+= 1
        if displayed != nil { displayed = nil }
    }

    func load(_ job: Job?, size: CGSize, scale: CGFloat, didLoad: ((URL, Bool) -> Void)? = nil,
              read: @MainActor (DirectArtworkRequest, CGSize, CGFloat) async -> CGImageBox? = { request, size, scale in
                  if request.diskOnly {
                      return await ImagePipeline.shared.diskArtwork(for: request.url, targetSize: size, scale: scale)
                  }
                  return await ImagePipeline.shared.imageBox(for: request.url, targetSize: size, scale: scale)
              }) async {
        guard !Task.isCancelled else { return }
        guard let job else { release(); return }
        if displayed?.job.request.canDissolve(into: job.request) == false { release() }
        generation &+= 1
        let token = generation
        guard job.request.isCurrent, displayed?.job != job else { return }
        let box: CGImageBox?
        if let displayed, displayed.job.request == job.request { box = CGImageBox(displayed.image) }
        else { box = await read(job.request, size, scale) }
        guard token == generation, job.request.isCurrent else { return }
        guard let box else { didLoad?(job.request.url, false); return }
        let prepared = await NuvioBackdropSample.prepare(box: box, mode: job.mode, background: Theme.canvas,
                                                        ambientOnly: job.ambientOnly && !job.request.diskOnly)
        guard token == generation, job.request.isCurrent else { return }
        displayed = Frame(job: job, image: box.image, prepared: prepared)
        didLoad?(job.request.url, true)
    }
}

/// Reuse the Classic scrims and crop. Updating one ArtImage in place avoids
/// stacking an outgoing view for every click during a rapid sequence.
struct HomeClassicBackdrop: View {
    let url: URL?
    let height: CGFloat
    let diskOnly: Bool
    let transition: HomeHeroTransition
    @VisibleArtworkRevision private var revision
    @Environment(\.railWidth) private var rail
    @Environment(\.displayScale) private var displayScale
    @Environment(\.motionPolicy) private var motion
    @State private var artwork = HomeHeroArtwork()

    static func imageSize(width: CGFloat, height: CGFloat) -> CGSize {
        CGSize(width: min(1920, max(1280, width)), height: height)
    }

    var body: some View {
        let request = DirectArtworkRequest(url, revision: revision, diskOnly: diskOnly)
        let job = request.map { HomeHeroArtwork.Job(request: $0, mode: .normal, ambientOnly: !motion.opaqueSurfaces) }
        let visible = artwork.visible(for: request)
        return GeometryReader { geometry in
            let width = geometry.size.width + rail
            Color.clear.overlay(alignment: .topLeading) {
                if let visible {
                    ArtImage(image: visible.image, scale: displayScale, width: width, height: height)
                        .contentTransition(.opacity)
                        .animation(motion.allowsMotion ? transition.animation(desktop: false) : nil,
                                   value: visible.job.request.url)
                        .offset(x: -rail)
                }
            }
            .task(id: job) {
                let size = diskOnly ? CGSize(width: 780, height: height) : Self.imageSize(width: width, height: height)
                await artwork.load(job, size: size, scale: diskOnly ? 1 : displayScale)
            }
        }
        .preference(key: AmbientArtKey.self, value: visible.flatMap { frame in
            frame.prepared.blurred.map { AmbientArt(id: frame.job.request.url, image: $0) }
        })
        .onDisappear { artwork.release() }
    }
}

/// Only cinematic mode allocates a blurred thumbnail on Desktop. Sample
/// the dominant tint once per image, independent of hover and scroll.
struct NuvioBackdrop: View {
    let url: URL?
    let layout: NuvioHeroLayout
    let mode: MetaBackgroundMode
    let shift: CGFloat
    var transition: HomeHeroTransition = .automatic
    var didLoad: ((URL, Bool) -> Void)? = nil
    @Environment(\.railWidth) private var rail
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.accessibilityReduceTransparency) private var flat
    @VisibleArtworkRevision private var revision
    @State private var artwork = HomeHeroArtwork()

    var body: some View {
        let request = DirectArtworkRequest(url, revision: revision)
        let visible = artwork.visible(for: request)
        let effective = flat ? MetaBackgroundMode.normal : mode
        let input = request.map { HomeHeroArtwork.Job(request: $0, mode: effective) }
        let tint = effective == .normal ? nil : visible?.prepared.tint
        let ambient = effective == .cinematic ? visible?.prepared.blurred : nil
        let width = max(1, layout.width + rail)
        return DesktopArtworkLayer(image: visible?.image, revision: revision, layout: layout,
                    color: tint ?? Theme.canvas, cinematic: effective == .cinematic,
                    reduced: reduced, scale: displayScale, shift: shift, transition: transition)
            .frame(width: width, height: layout.backdropHeight)
            .offset(x: -rail)
            .preference(key: NuvioBackdropTintKey.self, value: tint)
            .preference(key: AmbientArtKey.self, value: ambient.flatMap { image in
                visible.map { AmbientArt(id: $0.job.request.url, image: image) }
            })
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task(id: input) {
                await artwork.load(input, size: layout.imageSize(rail: rail), scale: displayScale, didLoad: didLoad)
            }
            .onDisappear { artwork.release() }
    }
}

struct NuvioBackdropSample: Sendable {
    let tint: Color?
    let blurred: CGImage?

    nonisolated static func prepare(box: CGImageBox, mode: MetaBackgroundMode, background: Color,
                                    ambientOnly: Bool = false) async -> Self {
        guard mode != .normal || ambientOnly else { return Self(tint: nil, blurred: nil) }
        let worker = Task.detached(priority: .utility) {
            autoreleasepool {
                let color = ambientOnly ? nil : dominant(box.image, background: background)
                let blur = (ambientOnly || mode == .cinematic) && !Task.isCancelled ? ArtBackdrop<EmptyView>.makeAmbient(box.image) : nil
                return Self(tint: color, blurred: blur)
            }
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }

    /// Small sRGB histogram. Choose the most frequent non-extreme swatch and
    /// use the same 42% artwork / 58% canvas blend as ThemeColors.kt.
    nonisolated private static func dominant(_ image: CGImage, background: Color) -> Color? {
        let side = 48
        guard !Task.isCancelled,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                     space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = bitmap.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        bitmap.interpolationQuality = .low
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        var groups: [Int: SIMD4<Int32>] = [:]
        groups.reserveCapacity(256)
        for i in stride(from: 0, to: side * side * 4, by: 4) {
            let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2])
            let light = max(r, g, b) + min(r, g, b)
            guard pixels[i + 3] > 160, light > 25, light < 485 else { continue }
            let key = (r >> 4) << 8 | (g >> 4) << 4 | (b >> 4)
            groups[key, default: .zero] &+= SIMD4(Int32(r), Int32(g), Int32(b), 1)
        }
        guard let value = groups.max(by: { lhs, rhs in
            lhs.value.w == rhs.value.w ? lhs.key < rhs.key : lhs.value.w < rhs.value.w
        })?.value else { return nil }
        let canvas = background.resolve(in: EnvironmentValues())
        let weight = 0.42 / (Double(value.w) * 255)
        return Color(.sRGB, red: Double(canvas.red) * 0.58 + Double(value.x) * weight,
                     green: Double(canvas.green) * 0.58 + Double(value.y) * weight,
                     blue: Double(canvas.blue) * 0.58 + Double(value.z) * weight)
    }
}

struct NuvioPageBackground: View {
    let tint: Color?
    let ambient: AmbientArt?
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.accessibilityReduceTransparency) private var flat

    var body: some View {
        ZStack {
            if flat { Theme.canvas }
            else {
                tint ?? Theme.canvas
                if let ambient {
                    GeometryReader { geometry in
                        Image(decorative: ambient.image, scale: 1)
                            .resizable().interpolation(.high).scaledToFill()
                            .contentTransition(.opacity)
                            .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                            .overlay {
                                LinearGradient(stops: [
                                    .init(color: .black.opacity(0.34), location: 0),
                                    .init(color: .black.opacity(0.48), location: 0.55),
                                    .init(color: .black.opacity(0.64), location: 1)
                                ], startPoint: .top, endPoint: .bottom)
                            }
                    }
                }
            }
        }
        .animation(NuvioDesktop.standard(400, reduced: reduced), value: ambient)
        .animation(NuvioDesktop.standard(400, reduced: reduced), value: tint)
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

private struct DesktopArtworkLayer: NSViewRepresentable {
    let image: CGImage?
    let revision: UInt64?
    let layout: NuvioHeroLayout
    let color: Color
    let cinematic: Bool
    let reduced: Bool
    let scale: CGFloat
    let shift: CGFloat
    let transition: HomeHeroTransition

    func makeNSView(context: Context) -> Surface { Surface(frame: .zero) }
    func updateNSView(_ view: Surface, context: Context) { view.apply(self) }
    static func dismantleNSView(_ view: Surface, coordinator: ()) { view.clear() }

    final class Surface: NSView {
        private let plane = CALayer()
        private let picture = CALayer()
        private let side = CAGradientLayer()
        private let top = CAGradientLayer()
        private let fade = CAGradientLayer()
        private weak var clip: NSClipView?
        private var model: DesktopArtworkLayer?
        private var lastOffset: CGFloat?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            clipsToBounds = false
            layer?.addSublayer(plane)
            plane.masksToBounds = true
            plane.addSublayer(picture)
            plane.addSublayer(side)
            plane.addSublayer(top)
            plane.mask = fade
            side.startPoint = CGPoint(x: 0, y: 0.5)
            side.endPoint = CGPoint(x: 1, y: 0.5)
            side.locations = [0, 0.08, 0.16, 0.26, 0.36, 0.46, 0.54]
            for gradient in [top, fade] {
                gradient.startPoint = CGPoint(x: 0.5, y: 0)
                gradient.endPoint = CGPoint(x: 0.5, y: 1)
            }
            setAccessibilityElement(false)
        }
        required init?(coder: NSCoder) { nil }

        func apply(_ next: DesktopArtworkLayer) {
            let prior = model
            model = next
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            if prior?.revision != next.revision || next.image == nil || next.reduced || next.transition == .immediate {
                picture.removeAllAnimations()
            }
            if prior?.image !== next.image {
                if prior?.revision == next.revision, let previous = prior?.image, let image = next.image,
                   !next.reduced, next.transition != .immediate {
                    let animation = CABasicAnimation(keyPath: "contents")
                    animation.fromValue = picture.presentation()?.contents ?? previous
                    animation.toValue = image
                    animation.duration = next.transition.duration(desktop: true)
                    animation.timingFunction = next.transition == .manual ? CAMediaTimingFunction(name: .easeOut)
                        : CAMediaTimingFunction(controlPoints: 0.2, 0, 0, 1)
                    picture.add(animation, forKey: "artwork")
                }
                picture.contents = next.image
            }
            if next.color != prior?.color || prior?.layout.detail != next.layout.detail || prior?.cinematic != next.cinematic {
                let color = NSColor(next.color)
                let fixed = next.layout.detail && !next.cinematic
                plane.backgroundColor = color.cgColor
                plane.mask = fixed ? nil : fade
                top.isHidden = fixed
                if fixed {
                    side.locations = [0, 0.12, 0.34, 0.62, 0.86, 1]
                    side.colors = [1.0, 0.98, 0.82, 0.35, 0.06, 0].map { color.withAlphaComponent($0).cgColor }
                } else {
                    side.locations = [0, 0.08, 0.16, 0.26, 0.36, 0.46, 0.54]
                    side.colors = [0.96, 0.90, 0.76, 0.54, 0.30, 0.12, 0.0].map { color.withAlphaComponent($0).cgColor }
                }
                top.colors = [color.withAlphaComponent(0.82).cgColor, color.withAlphaComponent(0).cgColor]
            }
            if prior?.layout != next.layout || prior?.cinematic != next.cinematic || prior?.image !== next.image {
                position(next)
            }
            connect()
            lastOffset = nil
            moved()
        }

        override func layout() {
            super.layout()
            connect()
            guard let model else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            position(model)
            lastOffset = nil
            moved()
            CATransaction.commit()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            connect()
        }

        private func connect() {
            let next = window == nil ? nil : enclosingScrollView?.contentView
            guard next !== clip else { return }
            NotificationCenter.default.removeObserver(self)
            clip = next
            if let next {
                NotificationCenter.default.addObserver(self, selector: #selector(moved),
                    name: NSView.boundsDidChangeNotification, object: next)
            }
        }

        private func position(_ next: DesktopArtworkLayer) {
            guard bounds.width > 0, bounds.height > 0 else { return }
            plane.frame = bounds
            side.frame = bounds
            top.frame = CGRect(x: 0, y: 0, width: bounds.width, height: min(bounds.height, 160 * next.layout.scale))
            fade.frame = bounds
            if next.cinematic {
                fade.colors = (0...16).map { index -> CGColor in
                    let t = CGFloat(index) / 16
                    let eased = t * t * t * (t * (t * 6 - 15) + 10)
                    return NSColor.black.withAlphaComponent(1 - eased).cgColor
                }
                fade.locations = (0...16).map { NSNumber(value: 0.58 + Double($0) / 16 * 0.42) }
            } else {
                let start = max(0, 1 - (300 * next.layout.scale) / bounds.height)
                fade.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
                fade.locations = [0, NSNumber(value: Double(start)), 1]
            }
            guard let image = next.image, image.width > 0, image.height > 0 else { return }
            let fit = max(bounds.width / CGFloat(image.width), bounds.height / CGFloat(image.height))
            let width = CGFloat(image.width) * fit, height = CGFloat(image.height) * fit
            picture.bounds = CGRect(x: 0, y: 0, width: width, height: height)
            // Compose BiasAlignment(0, -0.6) crops 20 percent from the top.
            picture.position = CGPoint(x: bounds.midX, y: height / 2 + (bounds.height - height) * 0.2)
        }

        @objc private func moved() {
            guard let model else { return }
            let offset = model.layout.artworkOffset(clip?.bounds.minY ?? 0, cinematic: model.cinematic)
            guard lastOffset != offset else { return }
            lastOffset = offset
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if model.layout.detail && !model.cinematic {
                plane.position = CGPoint(x: bounds.midX, y: bounds.midY + offset)
                plane.opacity = model.layout.detailOpacity(at: offset)
                picture.transform = CATransform3DIdentity
                CATransaction.commit()
                return
            }
            let motion = model.layout.parallax(offset, screenScale: model.scale)
            let shift = model.reduced ? 0 : model.shift
            let zoom = model.reduced ? 1 : motion.scale
            let translation = model.reduced ? 0 : min(0, offset) + motion.translation
            let crop = CATransform3DMakeTranslation(shift, translation, 0)
            picture.transform = CATransform3DScale(crop, zoom, zoom, 1)
            plane.opacity = model.layout.backdropHeight > model.layout.heroHeight ? motion.alpha : 1
            CATransaction.commit()
        }

        func clear() {
            NotificationCenter.default.removeObserver(self)
            clip = nil
            picture.removeAllAnimations()
            picture.contents = nil
            model = nil
        }
    }
}
