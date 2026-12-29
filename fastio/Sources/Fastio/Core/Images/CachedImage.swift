import SwiftUI
import Foundation
import CoreGraphics

extension EnvironmentValues {
    @Entry var artworkDemand: ArtworkDemand? = nil
}

// MARK: - CachedImage
//
// ImagePipeline downsamples away from the main thread. Only slow loads fade
// in. A covered search pane may keep the pixels already on screen.
// targetSize is measured in points and converted to pixels at display scale.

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

    @Environment(\.screenIsActive) private var screenActive
    @Environment(\.artworkIsVisible) private var tabVisible
    @Environment(\.artworkPhase) private var artwork
    @Environment(\.artworkDemand) private var demand
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var image: CGImageBox?
    @State private var loadedRequest: Request?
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

    private struct Request: Equatable {
        let url: URL?
        let size: CGSize
        let scale: CGFloat
        let diskOnly: Bool
        let profileRevision: UInt64
    }

    private struct Work: Equatable {
        let request: Request?
        let paused: Bool
    }

    private var request: Request? {
        let visibility = ArtworkVisibility.shared
        let retired = artwork.map { $0 == .released } ?? visibility.suspended
        guard ArtworkRetention.permitsView(tab: tabVisible, screenActive: screenActive,
                                           suspended: retired, offscreenHost: visibility.offscreenHost)
        else { return nil }
        // Quantize at display resolution so half-point Retina cells keep
        // their exact pixels without restarting work on subpixel movement.
        let scale = displayScale.isFinite && displayScale > 0 ? displayScale : 1
        let size = CGSize(width: (targetSize.width * scale).rounded(.up) / scale,
                          height: (targetSize.height * scale).rounded(.up) / scale)
        return Request(url: url, size: size, scale: scale, diskOnly: diskOnly,
                       profileRevision: visibility.profileRevision)
    }

    var body: some View {
        let request = request
        content(for: request)
            .task(id: Work(request: request, paused: artwork == .covered)) {
                guard !Task.isCancelled else { return }
                guard let request else { release(); return }
                if loadedRequest == request, image != nil {
                    if developing { developing = false }
                    return
                }
                guard artwork != .covered else {
                    if request != loadedRequest { release() }
                    return
                }
                await load(request)
            }
            .onDisappear(perform: release)
    }

    @ViewBuilder
    private func content(for request: Request?) -> some View {
        if let request {
            if let image, loadedRequest == request {
                CatalogArtworkFrames(box: image, content: picture)
                    .opacity(developing ? 0 : 1)
                    .background { if developing { placeholder() } }
            } else if loadedRequest == request || request.url == nil {
                failure()
            } else {
                placeholder()
            }
        } else {
            Color.clear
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

    private func release() {
        if image != nil { image = nil }
        if loadedRequest != nil { loadedRequest = nil }
        if developing { developing = false }
    }

    @MainActor
    private func load(_ request: Request) async {
        guard !Task.isCancelled else { return }
        release()
        guard let url = request.url else { return }
        let started = ContinuousClock.now
        let box = if request.diskOnly {
            await ImagePipeline.shared.diskArtwork(for: url, targetSize: request.size, scale: request.scale)
        } else {
            await ImagePipeline.shared.imageBox(for: url, targetSize: request.size, scale: request.scale, demand: demand)
        }
        guard !Task.isCancelled, self.request == request, !ArtworkVisibility.shared.suspended else { return }
        let fade = box != nil && !reduceMotion && !ArtworkVisibility.shared.offscreenHost &&
            ContinuousClock.now - started > .milliseconds(80)
        var still = Transaction()
        still.disablesAnimations = true
        withTransaction(still) {
            loadedRequest = request
            image = box
            developing = fade
        }
        guard fade else { return }
        do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
        guard !Task.isCancelled, loadedRequest == request else { return }
        withAnimation(.easeOut(duration: 0.2)) { developing = false }
    }
}
