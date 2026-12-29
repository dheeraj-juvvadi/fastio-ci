import SwiftUI
import ImageIO

extension EnvironmentValues {
    @Entry var catalogCardStyle = PosterCustomization()
    @Entry var playsCatalogAnimation = false
}

/// Keep compressed animation bytes in the image cache. Decode only the frame
/// required by a visible view, with ImageIO's full-frame caching disabled.
actor CatalogAnimation {
    nonisolated let count: Int
    private let data: Data
    private let pixel: Int
    private var source: CGImageSource?

    init(data: Data, count: Int, pixel: Int) {
        self.data = data
        self.count = count
        self.pixel = pixel
    }

    nonisolated static func canAnimate(permitted: Bool, tabActive: Bool, sceneActive: Bool, reduceMotion: Bool) -> Bool {
        permitted && tabActive && sceneActive && !reduceMotion
    }

    @MainActor func play(_ show: (CGImage) -> Void) async {
        var index = 0
        while !Task.isCancelled {
            guard let (image, delay) = await frame(index), !Task.isCancelled else { return }
            show(image)
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            index = (index + 1) % count
        }
    }

    func frame(_ index: Int) -> (CGImage, TimeInterval)? {
        guard !Task.isCancelled, (0..<count).contains(index) else { return nil }
        if source == nil {
            source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        }
        guard let source else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: pixel,
            kCGImageSourceShouldCacheImmediately: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any]
        let values = (props?["{GIF}"] ?? props?["{WebP}"] ?? props?["{PNG}"]) as? [String: Any]
        let delay = (values?["UnclampedDelayTime"] ?? values?["DelayTime"]) as? Double ?? 0.1
        return (image, min(60, max(1.0 / 30, delay)))
    }
}

struct CatalogArtworkFrames<Content: View>: View {
    let box: CGImageBox
    @ViewBuilder var content: (CGImage) -> Content
    @Environment(\.playsCatalogAnimation) private var permitted
    @Environment(\.screenIsActive) private var active
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase

    var body: some View {
        if let animation = box.animation, !ArtworkVisibility.shared.suspended, CatalogAnimation.canAnimate(permitted: permitted,
            tabActive: active, sceneActive: phase == .active, reduceMotion: reduceMotion) {
            VisibleAnimation(box: box, animation: animation, content: content).id(ObjectIdentifier(box))
        } else { content(box.image) }
    }

    private struct VisibleAnimation: View {
        let box: CGImageBox
        let animation: CatalogAnimation
        var content: (CGImage) -> Content
        @State private var visible = false
        @State private var frame: CGImage?

        var body: some View {
            content(frame ?? box.image)
                .onScrollVisibilityChange(threshold: 0.1) { visible = $0 }
                .task(id: visible) {
                    guard visible else { frame = nil; return }
                    await animation.play { frame = $0 }
                }
        }
    }
}

extension View {
    func catalogArtwork<S: InsettableShape>(_ shape: S, surface: CardDepthSurface, highlighted: Bool) -> some View {
        modifier(CatalogCardStyle(shape: shape, surface: surface, highlighted: highlighted))
    }
}

private struct CatalogCardStyle<S: InsettableShape>: ViewModifier {
    let shape: S
    let surface: CardDepthSurface
    let highlighted: Bool
    @Environment(\.catalogCardStyle) private var style

    func body(content: Content) -> some View {
        let depth = style.depth
        let applies = depth.applies(surface)
        content
            .environment(\.playsCatalogAnimation, (style.animatedArtwork ?? .always).permits(highlighted: highlighted))
            .overlay {
                if applies {
                    ZStack {
                        if depth.sheenAlpha > 0 {
                            shape.fill(LinearGradient(colors: [.white.opacity(depth.sheenAlpha), .clear],
                                startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.22)))
                        }
                        if depth.edgeAlpha > 0 {
                            shape.strokeBorder(LinearGradient(colors: [.white.opacity(depth.edgeAlpha),
                                .white.opacity(depth.midAlpha), .white.opacity(depth.bottomAlpha)],
                                startPoint: .top, endPoint: .bottom), lineWidth: 1)
                        }
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
    }
}
