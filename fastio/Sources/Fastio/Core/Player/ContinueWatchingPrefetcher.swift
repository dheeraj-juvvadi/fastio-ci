import Foundation

// MARK: - X5 Continue Watching prefetch
//
// When Home appears, the top two resume rows may ask nvp for the span at the
// resume position, but ONLY when a link minted less than 2h15m ago is already
// in DebridLinkCache. That means zero requestdl and zero new provider calls.
// The daemon owns the prefetch; when it is absent this falls back to the old
// per-session control socket (a no-op outside playback).

@MainActor
final class ContinueWatchingPrefetcher {
    static let shared = ContinueWatchingPrefetcher()

    /// Poster and title updates can republish history several times while
    /// the user stays on Home. Only a changed playback target needs bytes.
    struct Target: Equatable {
        let key: String
        let seconds: Double

        static func leading(_ entries: [WatchHistoryEntry]) -> [Self] {
            entries.prefix(2).compactMap { entry in
                guard entry.durationSeconds > 0, entry.positionSeconds.isFinite else { return nil }
                return Self(key: WatchHistory.key(itemID: entry.itemID, season: entry.season, episode: entry.episode),
                            seconds: entry.positionSeconds)
            }
        }
    }

    private var requested: (PlaybackSourceAttempt.Scope, [Target])?
    private var task: Task<Void, Never>?

    private init() {}

    func prefetch(_ entries: [WatchHistoryEntry]) {
        let rows = Target.leading(entries)
        guard !rows.isEmpty else {
            task?.cancel()
            task = nil
            requested = nil
            return
        }
        let scope = PlaybackSourceAttempt.Scope.current
        guard requested?.0 != scope || requested?.1 != rows else { return }
        requested = (scope, rows)
        task?.cancel()
        let account = scope.resolverAccount
        task = Task {
            for entry in rows {
                guard !Task.isCancelled, PlaybackSourceAttempt.Scope.current == scope else { return }
                let key = entry.key
                guard let link = await DebridLinkCache.shared.entry(forPlaybackKey: key, account: account),
                      Date().timeIntervalSince(link.mintedAt) < DebridLinkCache.linkLifetime
                else { continue }
                guard !Task.isCancelled, PlaybackSourceAttempt.Scope.current == scope else { return }
                guard !RejectedPlaybackSources.shared.excludes(Stream(url: link.url), scope: scope) else { continue }
                let cacheKey = link.playbackKey ?? key
                let daemon = NvpDaemonClient.shared
                if await daemon.isAvailable(), !Task.isCancelled, PlaybackSourceAttempt.Scope.current == scope,
                   !RejectedPlaybackSources.shared.excludes(Stream(url: link.url), scope: scope),
                   await daemon.prefetch(
                       key: cacheKey,
                       url: link.url,
                       at: entry.seconds,
                       bytes: 2 * 1024 * 1024
                   ) {
                    continue
                }
                guard !Task.isCancelled, PlaybackSourceAttempt.Scope.current == scope,
                      !RejectedPlaybackSources.shared.excludes(Stream(url: link.url), scope: scope) else { return }
                await NvpControl.shared.prefetchURL(
                    link.url,
                    seconds: entry.seconds
                )
            }
        }
    }
}
