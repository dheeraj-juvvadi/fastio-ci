import SwiftUI
import CoreGraphics
import CoreImage

/// The selected tab can remain visible when the window loses keyboard focus.
/// Standalone surfaces follow screen activity and the existing host policy.
@propertyWrapper
struct VisibleArtworkRevision: DynamicProperty {
    @Environment(\.screenIsActive) private var active
    @Environment(\.artworkIsVisible) private var selected
    @Environment(\.artworkPhase) private var phase

    init() {}

    @MainActor var wrappedValue: UInt64? {
        let visibility = ArtworkVisibility.shared
        // Keep the request identity of a painted, temporarily covered pane.
        // DirectArtworkRequest.isCurrent still suspends actual image work.
        guard ArtworkRetention.permitsView(tab: selected, screenActive: active,
                                           suspended: phase.map { $0 == .released } ?? visibility.suspended,
                                           offscreenHost: visibility.offscreenHost)
        else { return nil }
        return visibility.profileRevision
    }
}

/// Image tasks change with the source, access mode or profile, never a scroll
/// offset. A hidden view has no request. Cancellation covers disappearing rows.
struct DirectArtworkRequest: Hashable, Sendable {
    let url: URL
    let revision: UInt64
    let diskOnly: Bool

    init?(_ url: URL?, revision: UInt64?, diskOnly: Bool = false) {
        guard let url, !url.absoluteString.isEmpty, let revision else { return nil }
        self.url = url
        self.revision = revision
        self.diskOnly = diskOnly
    }

    func canDissolve(into next: Self?) -> Bool {
        next?.revision == revision && next?.diskOnly == diskOnly
    }

    @MainActor var profileIsVisible: Bool {
        !ArtworkVisibility.shared.suspended && ArtworkVisibility.shared.profileRevision == revision
    }

    @MainActor var isCurrent: Bool { !Task.isCancelled && profileIsVisible }
}

/// Reuse the software renderer for the small colour fields. Neither blurred
/// intermediates nor source artwork belong in a separate Core Image cache.
enum ArtworkFieldRenderer {
    private static let context = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])

    static func render(_ image: CIImage, in extent: CGRect) -> CGImage? {
        context.createCGImage(image, from: extent)
    }
}

// MARK: - Backdrop
//
// The picture a page is built on. It runs edge to edge (under the rail), hands
// its colours to the page behind it, and changes by dissolving: the outgoing
// art stays until the next one is decoded, so there is never a black flash.

struct ArtBackdrop<Content: View>: View {
    let url: URL?
    let height: CGFloat?
    let showsArtwork: Bool
    let diskOnly: Bool
    /// Space a panel takes on the right. The picture moves clear of it and
    /// dissolves before its edge.
    var trailingInset: CGFloat = 0
    let content: Content
    @VisibleArtworkRevision private var revision
    @Environment(\.displayScale) private var displayScale
    @Environment(\.railWidth) private var railWidth
    @Environment(\.motionPolicy) private var motion
    @State private var shown: LoadedArt?

    struct LoadedArt: Identifiable {
        let request: DirectArtworkRequest
        var id: URL { request.url }
        let image: CGImage
        let ambient: CGImage?
    }

    init(url: URL?, height: CGFloat? = nil, showsArtwork: Bool = true, trailingInset: CGFloat = 0,
         diskOnly: Bool = false,
         @ViewBuilder content: () -> Content) {
        self.trailingInset = trailingInset
        self.url = url
        self.height = height
        self.showsArtwork = showsArtwork
        self.diskOnly = diskOnly
        self.content = content()
    }

    var body: some View {
        GeometryReader { geometry in
            let heroHeight = height ?? min(720, max(420, geometry.size.height * 0.55))
            let request = DirectArtworkRequest(url, revision: revision, diskOnly: diskOnly)
            let visible = shown?.request.canDissolve(into: request) == true ? shown : nil
            ZStack(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    if showsArtwork, let shown = visible {
                        ArtImage(image: shown.image, scale: displayScale,
                                 width: geometry.size.width + railWidth, height: heroHeight)
                            .id(shown.id)
                            .transition(.opacity)
                    }
                }
                .animation(visible == nil ? nil : motion.fade(0.18), value: visible?.id)
                .mask {
                    LinearGradient(stops: [
                        .init(color: .black, location: 0), .init(color: .black, location: 0.74),
                        .init(color: .black.opacity(trailingInset > 0 ? 0 : 1), location: 1)],
                        startPoint: .leading, endPoint: .trailing)
                }
                .offset(x: motion.backdropOffset(rail: railWidth, panel: trailingInset))
                .animation(nil, value: trailingInset)
                .allowsHitTesting(false)
                if showsArtwork, visible != nil {
                    // The picture's own shade moves with it; the copy does not.
                    LinearGradient(stops: [.init(color: .black.opacity(0.62), location: 0), .init(color: .black.opacity(0.5), location: 0.55),
                                           .init(color: .clear, location: 1)], startPoint: .leading, endPoint: .trailing)
                        .frame(width: geometry.size.width * 0.5 + railWidth, height: heroHeight)
                        .mask { LinearGradient(stops: [.init(color: .black, location: 0.5), .init(color: .clear, location: 1)],
                                               startPoint: .top, endPoint: .bottom) }
                        .offset(x: -railWidth)
                        .opacity(trailingInset > 0 ? 1 : 0)
                        .animation(motion.fade(0.12), value: trailingInset > 0)
                        .allowsHitTesting(false)
                }
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
            .preference(key: AmbientArtKey.self, value: visible.flatMap { art in
                art.ambient.map { AmbientArt(id: art.id, image: $0) }
            })
            .task(id: request) {
                guard !Task.isCancelled else { return }
                guard let request else { release(); return }
                guard request.isCurrent, shown?.request != request else { return }
                if shown?.request.canDissolve(into: request) == false { release() }
                let url = request.url
                let size = CGSize(width: min(1920, max(1280, geometry.size.width + railWidth)), height: heroHeight)
                let box = if diskOnly {
                    await ImagePipeline.shared.diskArtwork(for: url, targetSize: CGSize(width: 780, height: heroHeight), scale: 1)
                } else {
                    await ImagePipeline.shared.imageBox(for: url, targetSize: size, scale: displayScale)
                }
                guard request.isCurrent else { return }
                let ambient = if diskOnly { nil as CGImage? } else {
                    await Task.detached(priority: .userInitiated) {
                        box.flatMap { Self.makeAmbient($0.image) }
                    }.value
                }
                guard request.profileIsVisible else { return }
                guard !Task.isCancelled else { return }
                shown = box.map { LoadedArt(request: request, image: $0.image, ambient: ambient) }
            }
        }
        .onDisappear(perform: release)
        .artContext(url != nil)
    }

    private func release() {
        if shown != nil { shown = nil }
    }

    nonisolated static func makeAmbient(_ image: CGImage) -> CGImage? {
        autoreleasepool { blurThumbnail(image) }
    }

    private nonisolated static func blurThumbnail(_ image: CGImage) -> CGImage? {
        let width = 96
        let height = max(1, Int(Double(image.height) / Double(image.width) * Double(width)))
        guard let bitmap = CGContext(data: nil, width: width, height: min(96, height),
                                     bitsPerComponent: 8, bytesPerRow: width * 4,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(min(96, height))))
        guard let thumbnail = bitmap.makeImage() else { return nil }
        let input = CIImage(cgImage: thumbnail)
        let blurred = input.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: ["inputRadius": 12])
        return ArtworkFieldRenderer.render(blurred, in: input.extent)
    }
}

extension ArtBackdrop where Content == EmptyView {
    init(url: URL?, height: CGFloat? = nil, showsArtwork: Bool = true, trailingInset: CGFloat = 0, diskOnly: Bool = false) {
        self.init(url: url, height: height, showsArtwork: showsArtwork, trailingInset: trailingInset, diskOnly: diskOnly) { EmptyView() }
    }
}

/// The scroll transform follows the viewport directly. Static artwork has
/// no entrance zoom or ongoing geometry work when motion is disabled.
struct ArtImage: View {
    let image: CGImage
    let scale: CGFloat
    let width: CGFloat
    let height: CGFloat
    @Environment(\.motionPolicy) private var motion

    var body: some View {
        let parallax = motion.allowsMotion
        let strong = motion.opaqueSurfaces
        Image(decorative: image, scale: scale)
            .resizable()
            .scaledToFill()
            .frame(width: width, height: height, alignment: .top)
            .clipped()
            .overlay {
                // Copy column: enough shade for text over the brightest art,
                // gone by the middle so the picture keeps its colour.
                LinearGradient(
                    stops: [.init(color: .black.opacity(strong ? 0.94 : 0.66), location: 0),
                            .init(color: .black.opacity(strong ? 0.82 : 0.54), location: 0.22),
                            .init(color: .black.opacity(strong ? 0.5 : 0.22), location: 0.46),
                            .init(color: .clear, location: 0.66)],
                    startPoint: .leading, endPoint: .trailing)
            }
            .overlay {
                LinearGradient(
                    stops: [.init(color: .black.opacity(0.28), location: 0),
                            .init(color: .clear, location: 0.16),
                            .init(color: .clear, location: 0.5),
                            .init(color: .black.opacity(0.34), location: 1)],
                    startPoint: .top, endPoint: .bottom)
            }
            .mask {
                LinearGradient(
                    stops: [.init(color: .white, location: 0),
                            .init(color: .white, location: 0.62),
                            .init(color: .white.opacity(0.72), location: 0.78),
                            .init(color: .white.opacity(0.24), location: 0.92),
                            .init(color: .clear, location: 1)],
                    startPoint: .top, endPoint: .bottom)
            }
            .visualEffect { content, proxy in
                let scrolled = parallax ? max(0, -proxy.frame(in: .scrollView(axis: .vertical)).minY) : 0
                return content.offset(y: scrolled * 0.18)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// MARK: - Page wash
//
// The page behind the content takes its colours from the art on it, so the
// warmth of a picture carries down the whole screen instead of stopping at the
// hero's edge. It stays put while the content scrolls.

struct AmbientArt: Equatable {
    let id: URL
    let image: CGImage

    static func == (a: AmbientArt, b: AmbientArt) -> Bool { a.id == b.id && a.image === b.image }
}

struct AmbientArtKey: PreferenceKey {
    static let defaultValue: AmbientArt? = nil
    static func reduce(value: inout AmbientArt?, nextValue: () -> AmbientArt?) {
        value = nextValue() ?? value
    }
}

struct PageWash: View {
    let art: AmbientArt?
    @Environment(\.motionPolicy) private var motion

    var body: some View {
        ZStack {
            Theme.canvas
            if let art, !motion.opaqueSurfaces {
                GeometryReader { proxy in
                    Image(decorative: art.image, scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFill()
                        // Overscan: the art's own edges never show as a band.
                        .frame(width: proxy.size.width * 1.25, height: proxy.size.height * 1.25)
                        .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                        .saturation(1.5)
                        .opacity(0.4)
                }
                .clipped()
                .id(art.id)
                .transition(.opacity)
                LinearGradient(colors: [Theme.canvas.opacity(0.22), Theme.canvas.opacity(0.36), Theme.canvas.opacity(0.58)],
                               startPoint: .top, endPoint: .bottom)
            }
        }
        .animation(motion.opaqueSurfaces || art == nil ? nil : motion.fade(0.18), value: art)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

extension View {
    /// Paints the page with the colours of the artwork inside it.
    func artPage() -> some View {
        backgroundPreferenceValue(AmbientArtKey.self) { art in
            PageWash(art: art).ignoresSafeArea()
        }
    }
}
