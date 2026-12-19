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

/// A single decoded picture, independent of metadata, progress and picker
/// layout. Transforming the composition never requests another image size.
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

    @VisibleArtworkRevision private var revision
    @Environment(\.railWidth) private var railWidth
    @Environment(\.displayScale) private var scale
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var choice = DetailArtworkChoice()
    @State private var picture: CGImage?
    @State private var loaded: DirectArtworkRequest?
    @State private var fallbackReady = false

    private var request: DirectArtworkRequest? {
        guard let revision else { return nil }
        let url = choice.candidate(remembered: DetailArtworkHistory.shared[key], catalog: catalog, metadata: metadata,
                                   localized: localized, poster: poster, allowPoster: allowPoster || fallbackReady)
        return DirectArtworkRequest(url, revision: revision)
    }

    var body: some View {
        let width = max(1, viewport.width + railWidth)
        let request = request
        // A syntactically valid catalog URL can still fail to decode. Start
        // the grace period whenever the last wide candidate is exhausted.
        let waitingForWideArt = request == nil && picture == nil && !allowPoster && !fallbackReady ? revision : nil
        ZStack(alignment: .topLeading) {
            if let request, loaded == request, let picture {
                let portrait = picture.width < picture.height
                Image(decorative: picture, scale: scale)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: portrait ? .fit : .fill)
                    .frame(width: width, height: height, alignment: portrait ? .trailing : .top)
                    .clipped()
                    .offset(x: portrait ? -panelSpace : -panelSpace * 0.5)
                    .mask {
                        LinearGradient(stops: [
                            .init(color: .clear, location: 0),
                            .init(color: .black.opacity(0.12), location: 0.22),
                            .init(color: .black.opacity(contrast == .increased ? 0.29 : 0.56), location: 0.47),
                            .init(color: .black, location: 0.74),
                            .init(color: panelSpace > 0 ? .clear : .black, location: 1)
                        ], startPoint: .leading, endPoint: .trailing)
                        .frame(width: max(1, width - panelSpace))
                        .frame(width: width, alignment: .leading)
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
        .frame(width: width, height: height, alignment: .topLeading)
        .offset(x: -railWidth)
        .frame(width: viewport.width, height: height, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: waitingForWideArt) {
            guard let waitingForWideArt else { return }
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard !Task.isCancelled, revision == waitingForWideArt, picture == nil else { return }
            fallbackReady = true
        }
        .task(id: request) {
            guard !Task.isCancelled else { return }
            guard let request else { release(); return }
            guard request.isCurrent, picture == nil || request != loaded else { return }
            if request != loaded { release() }
            let target = request.url
            let size = CGSize(width: min(1920, max(1280, width)), height: height)
            let box = await ImagePipeline.shared.imageBox(for: target, targetSize: size, scale: scale)
            guard request.isCurrent else { return }
            guard let box else {
                choice.failed.insert(target)
                return
            }
            choice.displayed = target
            loaded = request
            picture = box.image
            DetailArtworkHistory.shared.remember(target, for: key)
        }
        .onDisappear(perform: release)
    }

    private func release() {
        if picture != nil { picture = nil }
    }
}
