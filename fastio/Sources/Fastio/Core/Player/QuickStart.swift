import Foundation

/// Quick start, then upgrade (docs/plan/quickstart-upgrade.md): a large pick
/// starts on a moderate source of the same title, and the session switches to
/// the pick once nvp holds it ahead of the playhead.
enum QuickStart {
    static let largePickBytes: Int64 = 15 * 1_000_000_000
    static let maxStartBytes: Int64 = 8 * 1_000_000_000
    static let minStartBytes: Int64 = 1 * 1_000_000_000

    /// The source to start on, or nil to play the pick directly. Link streams
    /// only (no provider call is needed for either side), never header-proxied
    /// streams, and the start source must match the pick's cached state.
    static func startSource(for pick: Stream, among streams: [Stream], automatic: Bool = true) -> Stream? {
        // A manual source choice is authoritative, including large files.
        guard automatic else { return nil }
        guard isLinkStream(pick), let pickSize = pick.exactSizeBytes,
              pickSize >= largePickBytes else { return nil }
        let candidates = streams.filter { candidate in
            guard candidate.availability.canStartAutomatically, candidate.url != pick.url, isLinkStream(candidate),
                  let size = candidate.exactSizeBytes,
                  (minStartBytes...maxStartBytes).contains(size),
                  candidate.quality == "1080p" else { return false }
            return !pick.isCached || candidate.isCached
        }
        // Best picture within the decent-size band.
        return candidates.max { ($0.exactSizeBytes ?? 0) < ($1.exactSizeBytes ?? 0) }
    }

    static func isLinkStream(_ stream: Stream) -> Bool {
        guard let url = stream.url?.trimmingCharacters(in: .whitespacesAndNewlines),
              !url.isEmpty, URL(string: url) != nil else { return false }
        return (stream.behaviorHints?.proxyHeaders?.request ?? [:]).isEmpty
    }
}

/// The picked source the session upgrades to.
struct UpgradeTarget: Sendable, Equatable {
    var url: String
    var cacheKey: String
    var sizeBytes: Int64?
    var sourceAttempt: PlaybackSourceAttempt? = nil
    var scenePreview: ScenePreviewSheet? = nil
    var label: String
    /// The pick's `DebridLinkCache` key under the TorBox account that will mint
    /// for this session. The session renews the upgraded link only when this
    /// key holds an entry for exactly that link, episode and account.
    var resolveKey: String? = nil

    static func resolveKey(for pick: Stream, season: Int?, episode: Int?, torboxKey: String) -> String? {
        let key = torboxKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, let hash = pick.infoHash?.trimmingCharacters(in: .whitespacesAndNewlines),
              !hash.isEmpty else { return nil }
        return DebridResolveKey.make(hash: hash, fileIdx: pick.debridFileIdx, season: season, episode: episode,
                                     account: DebridResolveKey.account(key))
    }
}
