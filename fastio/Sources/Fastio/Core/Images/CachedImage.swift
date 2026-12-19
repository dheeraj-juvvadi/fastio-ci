import SwiftUI
import CoreGraphics

// MARK: - CachedImage
//
// AsyncImage replacement backed by `ImagePipeline`: decodes a downsampled
// CGImage off the main thread, fades it in over 150 ms and reuses the memory +
// disk tiers. `targetSize` is the on-screen point size; the pipeline converts
// it to pixels with the current display scale. The load task is cancelled when
// the view disappears.

struct CachedImage<Placeholder: View, Failure: View>: View {
    let url: URL?
    var contentMode: ContentMode
    var targetSize: CGSize
    /// Crop focus, like CSS `object-position`. `.center` keeps the old
    /// aspect-fill behaviour; anything else pins that fraction of the image to
    /// the same fraction of the frame when the image overflows.
    var diskOnly: Bool
    var focus: UnitPoint
    var placeholder: () -> Placeholder
    var failure: () -> Failure

    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var image: CGImageBox?
    @State private var failed = false
    /// True for the first frame of a slow arrival, so the image fades in. No
    /// blur: a screen of posters arriving at once was a screen of live filters.
    @State private var developing = false

    init(
        url: URL?,
        contentMode: ContentMode = .fill,
        targetSize: CGSize = .zero,
        focus: UnitPoint = .center,
        diskOnly: Bool = false,
        @ViewBuilder placeholder: @escaping () -> Placeholder,
        @ViewBuilder failure: @escaping () -> Failure
    ) {
        self.url = url
        self.contentMode = contentMode
        self.targetSize = targetSize
        self.focus = focus
        self.diskOnly = diskOnly
        self.placeholder = placeholder
        self.failure = failure
    }

    private var loadID: String {
        guard let url else { return "none" }
        return "\(url.absoluteString)#\(Int(targetSize.width))x\(Int(targetSize.height))"
    }

    var body: some View {
        content
            .task(id: loadID) { await load() }
            .animation(.easeInOut(duration: 0.15), value: image == nil)
            .onDisappear { if diskOnly { image = nil } }
    }

    @ViewBuilder
    private var content: some View {
        if let image {
            CatalogArtworkFrames(box: image, content: picture)
                .opacity(developing ? 0 : 1)
                .background { if developing { placeholder() } }
        } else if failed {
            failure()
        } else {
            placeholder()
        }
    }

    @ViewBuilder
    private func picture(_ image: CGImage) -> some View {
            if focus == .center {
                Image(decorative: image, scale: displayScale)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                GeometryReader { geo in
                    let size = Self.displaySize(for: image, in: geo.size, mode: contentMode)
                    Image(decorative: image, scale: displayScale)
                        .resizable()
                        .frame(width: size.width, height: size.height)
                        .offset(x: (geo.size.width - size.width) * focus.x,
                                y: (geo.size.height - size.height) * focus.y)
                }
            }
    }

    /// The scaled size an `.aspectRatio(contentMode:)` image takes inside
    /// `container`, so the crop focus can be computed without guessing.
    private static func displaySize(for image: CGImage, in container: CGSize,
                                    mode: ContentMode) -> CGSize {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        guard width > 0, height > 0, container.width > 0, container.height > 0 else {
            return container
        }
        let ratio = mode == .fill
            ? max(container.width / width, container.height / height)
            : min(container.width / width, container.height / height)
        return CGSize(width: width * ratio, height: height * ratio)
    }

    @MainActor
    private func load() async {
        guard let url else {
            failed = true
            return
        }
        image = nil
        failed = false
        developing = false
        let started = ContinuousClock.now
        let box = if diskOnly {
            await ImagePipeline.shared.diskArtwork(for: url, targetSize: targetSize, scale: displayScale)
        } else {
            await ImagePipeline.shared.imageBox(for: url, targetSize: targetSize, scale: displayScale)
        }
        guard !Task.isCancelled else { return }
        if let box {
            // Memory hits (under ~80 ms) appear at once; anything fetched or
            // decoded fades in.
            guard !reduceMotion, ContinuousClock.now - started > .milliseconds(80) else {
                withAnimation(.easeInOut(duration: 0.15)) { image = box }
                return
            }
            var still = Transaction()
            still.disablesAnimations = true
            withTransaction(still) {
                developing = true
                image = box
            }
            // Let the hidden first frame draw before fading it in.
            try? await Task.sleep(for: .milliseconds(16))
            withAnimation(.easeOut(duration: 0.2)) { developing = false }
        } else {
            failed = true
        }
    }
}
