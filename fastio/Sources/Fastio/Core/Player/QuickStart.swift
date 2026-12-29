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
        guard let pickSize = pick.exactSizeBytes, pickSize >= largePickBytes,
              let pickedURL = linkURL(pick) else { return nil }
        let cachedOnly = pick.isCached
        var best: Stream?
        var bestSize: Int64 = 0
        // Check the cheap size bound first. Smaller rows can't improve the
        // answer and need neither URL parsing nor title tokenization.
        for candidate in streams {
            guard let size = candidate.exactSizeBytes, size > bestSize,
                  (minStartBytes...maxStartBytes).contains(size) else { continue }
            let availability = candidate.availability
            guard availability.canStartAutomatically, !cachedOnly || availability == .cached,
                  let url = linkURL(candidate), url != pickedURL,
                  candidate.quality == "1080p" else { continue }
            best = candidate
            bestSize = size
            if size == maxStartBytes { break }
        }
        return best
    }

    static func isLinkStream(_ stream: Stream) -> Bool {
        linkURL(stream) != nil
    }

    /// Only the transports nvp accepts. Never bypass a server lease, re-use
    /// a header-protected link without its credentials, or warm a local file.
    static func linkURL(_ stream: Stream) -> String? {
        guard stream.siloSelection == nil, stream.behaviorHints?.proxyHeaders?.request?.isEmpty != false,
              let raw = stream.url?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host?.isEmpty == false else { return nil }
        return url.absoluteString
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
