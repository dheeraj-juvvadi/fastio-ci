import Foundation
import Combine

// MARK: - Stream presentation model

/// A stream tagged with the addon that returned it (the upstream
/// `StreamItem.addonName` / `addonLogo`, and per-addon grouping).
enum StreamProviderKind: Hashable, Sendable { case addon, plugin, server }

struct ScoredStream: Identifiable, Hashable, Sendable {
    var stream: Stream
    let addonName: String
    let addonLogo: String?
    /// Manifest base of the addon that produced this stream; the refresh path
    /// re-queries it to re-mint an expired link.
    var addonBase: String? = nil
    var addonID: UUID? = nil
    var sourceOrder: Int = 0
    var providerKind: StreamProviderKind = .addon
    var pluginScraperID: String? = nil

    var providerID: String { addonID?.uuidString ?? addonBase ?? addonName }
    var id: String {
        let identity: [String]
        if let hash = stream.infoHash, !hash.isEmpty {
            identity = [providerID, hash.lowercased(), stream.debridFileIdx.map(String.init) ?? "-",
                        stream.sizeBytes.map(String.init) ?? "-"]
        } else if let url = stream.url ?? stream.externalUrl {
            identity = [providerID, url]
        } else {
            identity = [providerID, stream.id, stream.debridFileIdx.map(String.init) ?? "-",
                        stream.sizeBytes.map(String.init) ?? "-", stream.behaviorHints?.filename ?? ""]
        }
        return identity.map { "\($0.utf8.count):\($0)" }.joined(separator: "|")
    }

    /// The upstream `instantServiceLabel`: cached debrid streams are labelled
    /// "- <Provider> Instant" next to the stream label.
    var instantLabel: String? {
        stream.isCached ? "Instant" : nil
    }
}

// MARK: - Ordering

/// Ordering ported from the streams pipeline: a cached stream (as reported by
/// the addon/debrid via `behaviorHints.cached`) sorts first, then quality rank
/// descending (2160p > 1440p > 1080p > 720p > 480p > CAM), then file size
/// descending. Microsoft-style title compare breaks ties. The upstream debrid
/// default additionally ranks visual/audio/encode tags; those signals are not
/// present in the Stremio `Stream` model.
enum StreamOrdering {
    static func qualityRank(_ quality: String?) -> Int {
        switch quality {
        case "2160p": return 6
        case "1440p": return 5
        case "1080p": return 4
        case "720p": return 3
        case "480p": return 2
        case "CAM": return 1
        default: return 0
        }
    }

    static func sorted(_ items: [ScoredStream]) -> [ScoredStream] {
        let preferCached = Settings.shared.debrid.useCachedStreams
        let preferred = Settings.shared.playback.preferQuality
        let preferredRank = qualityRank(preferred)
        // Parse quality/size once per stream, not on every comparison.
        let keyed = items.map { item in
            (item: item, cached: item.stream.isCached, quality: qualityRank(item.stream.quality),
             size: item.stream.sizeBytes ?? 0, name: item.stream.name ?? item.stream.title ?? "")
        }
        return keyed.sorted { lhs, rhs in
            if preferCached, lhs.cached != rhs.cached { return lhs.cached }
            let lq = lhs.quality, rq = rhs.quality
            if preferredRank > 0, (lq == preferredRank) != (rq == preferredRank) {
                return lq == preferredRank
            }
            if lq != rq { return lq > rq }
            if lhs.size != rhs.size { return lhs.size > rhs.size }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }.map(\.item)
    }
}
