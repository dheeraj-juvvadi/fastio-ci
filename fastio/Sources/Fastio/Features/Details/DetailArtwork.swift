import SwiftUI

/// Store only successful URL decisions. The shared pipeline owns image caching.
struct DetailArtworkKey: Hashable, Sendable {
    let profile: UUID?
    let type: MediaType
    let itemID: String

    init(_ item: MediaItem, profile: UUID?) {
        self.profile = profile
        type = item.type
        itemID = item.id
    }
}

struct DetailArtworkHistory {
    @MainActor static var shared = Self()
    private var choices = [DetailArtworkKey: URL]()
    private var order = [DetailArtworkKey]()
    private let capacity: Int

    init(capacity: Int = 128) { self.capacity = max(1, capacity) }

    subscript(key: DetailArtworkKey) -> URL? { choices[key] }

    mutating func remember(_ url: URL, for key: DetailArtworkKey) {
        if choices[key] == url { return }
        order.removeAll { $0 == key }
        if order.count == capacity { choices.removeValue(forKey: order.removeFirst()) }
        order.append(key)
        choices[key] = url
    }
}

struct DetailArtworkChoice: Equatable {
    var displayed: URL?
    var failed = Set<URL>()

    static func url(_ value: String?) -> URL? {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              url.isFileURL || (["http", "https"].contains(scheme) && url.host?.isEmpty == false) else { return nil }
        return url
    }

    /// A late metadata or localization response can repair a failed request,
    /// but must never swap out a picture the viewer has already seen.
    func candidate(remembered: URL?, catalog: String?, metadata: String?, localized: String?,
                   poster: String?, allowPoster: Bool) -> URL? {
        if let displayed, !failed.contains(displayed) { return displayed }
        return [remembered, Self.url(catalog), Self.url(metadata), Self.url(localized),
                allowPoster ? Self.url(poster) : nil]
            .compactMap { $0 }.first { !failed.contains($0) }
    }
}

/// ImagePipeline may supply an offline thumbnail when the requested size is
/// unavailable. Never promote it to a full-screen background or remember it
/// as the successful wide candidate on a later visit.
enum DetailArtworkSizing {
    static func canFill(_ pixels: CGSize, viewport: CGSize) -> Bool {
        guard pixels.width.isFinite, pixels.height.isFinite, pixels.width > pixels.height else { return false }
        let minimumWidth = min(1280, max(720, viewport.width * 0.8))
        let minimumHeight = min(720, max(405, viewport.height * 0.7))
        return pixels.width >= minimumWidth && pixels.height >= minimumHeight
    }

    static func fitted(_ pixels: CGSize, viewport: CGSize, scale: CGFloat) -> CGSize {
        guard pixels.width > 0, pixels.height > 0 else { return .zero }
        let factor = max(0, min(1 / max(1, scale), viewport.width / pixels.width, viewport.height / pixels.height))
        return CGSize(width: pixels.width * factor, height: pixels.height * factor)
    }
}

/// A request includes title identity even when two providers return the same
/// URL. The synchronous visibility check also covers SwiftUI's first frame
/// before the replacement .task has had a chance to run.
struct DetailArtworkBuffer {
    struct Job: Equatable {
        let key: DetailArtworkKey
        let request: DirectArtworkRequest
        let mode: MetaBackgroundMode
    }

    struct Frame {
        let job: Job
        let image: CGImage
        let sample: NuvioBackdropSample
        let wide: Bool
    }

    private(set) var requested: Job?
    private(set) var staged: Frame?
    private var displayed: Frame?

    func visible(for job: Job?) -> Frame? {
        guard let job, let displayed, displayed.job.key == job.key,
              displayed.job.request.revision == job.request.revision else { return nil }
        return displayed
    }

    mutating func begin(_ job: Job?) {
        guard requested != job else { return }
        displayed = visible(for: job)
        staged = nil
        requested = job
    }

    mutating func stage(_ frame: Frame) {
        guard frame.job == requested else { return }
        staged = frame
    }

    @discardableResult
    mutating func publish(_ job: Job?, moving: Bool) -> Frame? {
        guard !moving, let staged, staged.job == job, requested == job else { return nil }
        displayed = staged
        self.staged = nil
        return staged
    }
}

/// Both surfaces share one image and a fixed decode size. Neither scroll nor
/// presentation progress participates in the load identity.
struct DetailArtwork: View {
    let key: DetailArtworkKey
    let catalog: String?
    let metadata: String?
    let localized: String?
    let poster: String?
    let allowPoster: Bool
    let viewport: CGSize
    let height: CGFloat
    let panelSpace: CGFloat
    let desktop: NuvioHeroLayout?
    let mode: MetaBackgroundMode
    let scroll: DetailScrollMemory
    let pose: DetailSourcePose
    let moving: Bool

    @VisibleArtworkRevision private var revision
    @Environment(\.artworkPhase) private var phase
    @Environment(\.railWidth) private var railWidth
    @Environment(\.displayScale) private var scale
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var flat
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var choice = DetailArtworkChoice()
    @State private var buffer = DetailArtworkBuffer()
    @State private var fallbackReady = false

    private struct Work: Equatable {
        let job: DetailArtworkBuffer.Job?
        let covered: Bool
    }

    private var job: DetailArtworkBuffer.Job? {
        let url = choice.candidate(remembered: DetailArtworkHistory.shared[key], catalog: catalog, metadata: metadata,
                                   localized: localized, poster: poster, allowPoster: allowPoster || fallbackReady)
        guard let request = DirectArtworkRequest(url, revision: revision) else { return nil }
        return .init(key: key, request: request, mode: desktop == nil || flat ? .normal : mode)
    }

    var body: some View {
        let job = job
        let frame = buffer.visible(for: job)
        let size = CGSize(width: max(1, viewport.width + railWidth), height: max(1, height))
        let waiting = job == nil && !allowPoster && !fallbackReady ? revision : nil
        let work = Work(job: job, covered: phase == .covered)
        let publishable = moving || work.covered ? nil : buffer.staged?.job
        ZStack(alignment: .topLeading) {
            if let desktop {
                let ambient = frame.flatMap { value in
                    value.sample.blurred.map { AmbientArt(id: value.job.request.url, image: $0) }
                }
                NuvioPageBackground(tint: frame?.sample.tint, ambient: ambient)
                    .frame(width: size.width, height: viewport.height)
                if let frame { desktopPicture(frame, size: size, layout: desktop) }
            } else if let frame {
                classicPicture(frame, size: size)
                    .offset(y: -scroll.offset)
            }
        }
        .frame(width: size.width, height: viewport.height, alignment: .topLeading)
        .offset(x: -railWidth)
        .frame(width: viewport.width, height: viewport.height, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .transaction { $0.disablesAnimations = true; $0.animation = nil }
        .task(id: waiting) {
            guard let waiting else { return }
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard !Task.isCancelled, revision == waiting else { return }
            fallbackReady = true
        }
        .task(id: work) {
            guard !Task.isCancelled else { return }
            buffer.begin(job)
            guard !work.covered, let job, job.request.isCurrent,
                  buffer.visible(for: job)?.job != job, buffer.staged?.job != job else { return }
            await load(job, size: size)
        }
        .onChange(of: publishable) { _, ready in
            guard let ready, ready == job, ready.request.isCurrent,
                  let frame = buffer.publish(ready, moving: moving), frame.wide else { return }
            choice.displayed = ready.request.url
            DetailArtworkHistory.shared.remember(ready.request.url, for: key)
        }
        .onDisappear { buffer.begin(nil) }
    }

    private func load(_ job: DetailArtworkBuffer.Job, size: CGSize) async {
        let url = job.request.url
        let target = CGSize(width: min(1920, max(1280, size.width)), height: size.height)
        let box = await ImagePipeline.shared.imageBox(for: url, targetSize: target, scale: scale)
        guard job.request.isCurrent, job == buffer.requested else { return }
        guard let box else { choice.failed.insert(url); return }
        let pixels = CGSize(width: box.image.width, height: box.image.height)
        let wide = DetailArtworkSizing.canFill(pixels, viewport: size)
        // Try metadata and localized wide art before a bounded poster. A
        // small poster never occupies the full frame, even on a narrow page.
        if !wide && url != DetailArtworkChoice.url(poster) {
            choice.failed.insert(url)
            return
        }
        let sample = await NuvioBackdropSample.prepare(box: box, mode: wide ? job.mode : .normal, background: Theme.canvas)
        guard job.request.isCurrent, job == buffer.requested else { return }
        buffer.stage(.init(job: job, image: box.image, sample: sample, wide: wide))
    }

    @ViewBuilder private func picture(_ frame: DetailArtworkBuffer.Frame, size: CGSize) -> some View {
        let pixels = CGSize(width: frame.image.width, height: frame.image.height)
        let image = Image(decorative: frame.image, scale: scale).resizable().interpolation(.high)
        if frame.wide && DetailArtworkSizing.canFill(pixels, viewport: size) {
            let factor = max(size.width / pixels.width, size.height / pixels.height)
            let w = pixels.width * factor, h = pixels.height * factor
            image.frame(width: w, height: h)
                .offset(x: (size.width - w) * 0.5, y: (size.height - h) * (desktop == nil ? 0 : 0.2))
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .clipped()
        } else {
            let fit = DetailArtworkSizing.fitted(pixels, viewport: size, scale: scale)
            image.frame(width: fit.width, height: fit.height)
                .frame(width: size.width, height: size.height, alignment: .trailing)
        }
    }

    private func desktopPicture(_ frame: DetailArtworkBuffer.Frame, size: CGSize, layout: NuvioHeroLayout) -> some View {
        let cinematic = frame.job.mode == .cinematic
        let t = 1 - pose.progress
        let y = scroll.offset
        let motion = layout.parallax(y, screenScale: scale)
        let fade = cinematic ? motion.alpha : layout.detailOpacity(at: y)
        let tint = frame.sample.tint ?? Theme.canvas
        return picture(frame, size: size)
            .scaleEffect(cinematic && !reduced ? 1 + (motion.scale - 1) * t : 1)
            .overlay {
                if cinematic {
                    NuvioHeroGradients(color: tint, scale: layout.scale).opacity(Double(t))
                } else {
                    LinearGradient(stops: [
                        .init(color: tint, location: 0), .init(color: tint.opacity(0.98), location: 0.12),
                        .init(color: tint.opacity(0.82), location: 0.34), .init(color: tint.opacity(0.35), location: 0.62),
                        .init(color: tint.opacity(0.06), location: 0.86), .init(color: .clear, location: 1)
                    ], startPoint: .leading, endPoint: .trailing).opacity(Double(t))
                }
            }
            .mask {
                LinearGradient(stops: [
                    .init(color: .black, location: 0.58),
                    .init(color: .black.opacity(cinematic ? Double(pose.progress) : 1), location: 1)
                ], startPoint: .top, endPoint: .bottom)
            }
            .opacity(1 - (1 - Double(fade)) * Double(t))
            .offset(y: cinematic ? (reduced ? -y : motion.translation - y) * t : 0)
    }

    private func classicPicture(_ frame: DetailArtworkBuffer.Frame, size: CGSize) -> some View {
        let inset = panelSpace * pose.progress
        return picture(frame, size: size)
            .offset(x: -inset * (frame.wide ? 0.5 : 1))
            .mask {
                LinearGradient(stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black.opacity(0.12), location: 0.22),
                    .init(color: .black.opacity(contrast == .increased ? 0.29 : 0.56), location: 0.47),
                    .init(color: .black, location: 0.74),
                    .init(color: .black.opacity(pose.docked ? 1 - Double(pose.progress) : 1), location: 1)
                ], startPoint: .leading, endPoint: .trailing)
                .frame(width: max(1, size.width - inset))
                .frame(width: size.width, alignment: .leading)
            }
            .overlay {
                LinearGradient(stops: [
                    .init(color: .clear, location: 0.37),
                    .init(color: DetailPalette.canvas.opacity(0.3), location: 0.69),
                    .init(color: DetailPalette.canvas, location: 1)
                ], startPoint: .top, endPoint: .bottom)
            }
    }
}
