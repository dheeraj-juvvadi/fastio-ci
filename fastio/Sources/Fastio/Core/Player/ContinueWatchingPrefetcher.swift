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

    private var task: Task<Void, Never>?

    private init() {}

    func prefetch(_ entries: [WatchHistoryEntry]) {
        task?.cancel()
        let rows = Array(entries.prefix(2))
        guard !rows.isEmpty else { return }
        let account = DebridResolveKey.account(Settings.shared.debrid.torboxAPIKey)
        let scope = PlaybackSourceAttempt.Scope.current
        task = Task {
            for entry in rows {
                guard !Task.isCancelled, entry.durationSeconds > 0 else { continue }
                let key = WatchHistory.key(
                    itemID: entry.itemID,
                    season: entry.season,
                    episode: entry.episode
                )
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
                       at: entry.positionSeconds,
                       bytes: 2 * 1024 * 1024
                   ) {
                    continue
                }
                guard !Task.isCancelled, PlaybackSourceAttempt.Scope.current == scope,
                      !RejectedPlaybackSources.shared.excludes(Stream(url: link.url), scope: scope) else { return }
                await NvpControl.shared.prefetchURL(
                    link.url,
                    seconds: entry.positionSeconds
                )
            }
        }
    }
}
