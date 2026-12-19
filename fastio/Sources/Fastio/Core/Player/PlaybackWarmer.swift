import Foundation

// MARK: - Details-page warm-up
//
// Opening a title, or resting on a stream row, asks nvp to walk the link's
// redirect once, pin the CDN host, read the head and Cues, and park a
// connection at the resume point (PlayerBridge.warm). The click then needs
// one CDN range and no new walk.
//
// Bounded so browsing never adds load: each link at most once per 10 min,
// at most 3 warms a minute, never while something plays. The details-page
// warm uses only a remembered link minted under 2h15m ago (zero provider
// calls); a row warm walks the addon link the click would walk anyway.

@MainActor
final class PlaybackWarmer {
    static let shared = PlaybackWarmer()

    private var warmed: [String: Date] = [:]
    private var recent: [Date] = []
    private var dwell: Task<Void, Never>?

    private init() {}

    /// Details page: warm the remembered source of `item` after a short
    /// dwell, so flicking through titles warms nothing.
    func detailsOpened(_ item: MediaItem) {
        dwell?.cancel()
        dwell = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled,
                  let (stream, source) = await ResumePlaybackCoordinator.cachedSource(for: item)
            else { return }
            self?.warm(stream: stream, source: source, itemID: item.id,
                       mediaType: item.type, season: source.season, episode: source.episode)
        }
    }

    func detailsClosed() {
        dwell?.cancel()
        dwell = nil
    }

    /// A stream row the user rests on, or the autoplay pick.
    func warm(stream: Stream, source: PlayerBridge.PlaybackSource?, itemID: String,
              mediaType: MediaType, season: Int?, episode: Int?,
              startFromBeginning: Bool = false) {
        guard stream.availability.canStartAutomatically, let url = stream.url, !url.isEmpty, !PlayerBridge.shared.isRunning else { return }
        let now = Date()
        let link = "\(itemID)|\(season ?? -1)|\(episode ?? -1)|\(url)"
        warmed = warmed.filter { now.timeIntervalSince($0.value) < 600 }
        recent = recent.filter { now.timeIntervalSince($0) < 60 }
        guard warmed[link] == nil, recent.count < 3 else { return }
        warmed[link] = now
        recent.append(now)
        PlayerBridge.shared.warm(stream: stream, source: source, itemID: itemID,
                                 mediaType: mediaType, season: season, episode: episode,
                                 startFromBeginning: startFromBeginning)
    }
}
