// Nuvio Desktop 0.1.44-beta, GPL-3.0. Adapted by Fastio, 2026-12-21.
// See fastio/Notices/NuvioDesktop. CalendarPremieres.kt, HomeLibraryPremieres.kt.
import SwiftUI

/// Only compact, first-episode metadata crosses to the Home UI. Build this
/// alongside the off-main poster membership lookup, never from a shelf body.
struct NuvioPremiereCandidate: Equatable, Sendable {
    let id: String
    let title: String
    let poster: String?
    let background: String?
    let first: Video?

    static func candidates(library: [LibraryItem], watched: [WatchedItem], history: [WatchHistoryEntry],
                           metadata: [String: MediaItem], year: Int) -> [Self] {
        var excluded = Set(history.map(\.itemID))
        for item in watched { excluded.insert(item.itemID) }
        let eligible = library.filter { item in
            guard ["series", "tv", "anime", "show", "tvshow"].contains(item.type.lowercased()),
                  !item.id.isEmpty, !item.id.hasPrefix("srv1:"), !excluded.contains(item.id) else { return false }
            if let release = item.releaseInfo, let start = Int(release.prefix(4)), start < year - 1 { return false }
            return true
        }
        var result: [Self] = []
        for saved in eligible.sorted(by: { $0.savedAt > $1.savedAt }) where excluded.insert(saved.id).inserted {
            let meta = metadata[saved.id]
            let first = meta?.videos?.first { $0.season == 1 && $0.episode == 1 }
            result.append(Self(id: saved.id, title: meta?.name ?? saved.name, poster: meta?.poster ?? saved.poster,
                               background: meta?.background ?? saved.banner, first: first))
            if result.count == 50 { break }
        }
        return result
    }
}

@MainActor @Observable final class NuvioPremiereFeed {
    private var fetched: [String: Video] = [:]
    var episodes: [String: Video] {
        owner == ContinueWatchingMetadata.Owner.current ? fetched : [:]
    }
    @ObservationIgnored private var attempted: [String: Date] = [:]
    private var owner: ContinueWatchingMetadata.Owner?

    struct Request: Equatable {
        let owner: ContinueWatchingMetadata.Owner
        let candidates: [NuvioPremiereCandidate]
    }

    func update(_ request: Request) async {
        let current = request.owner
        let candidates = request.candidates
        guard current == ContinueWatchingMetadata.Owner.current, !Task.isCancelled else { return }
        if owner != current {
            owner = current
            attempted.removeAll()
            if !fetched.isEmpty { fetched = [:] }
        }
        guard current.profile != nil, !SnapshotHarness.isActive, !IsolatedRun.isActive else { return }
        let now = Date()
        let pending = candidates.filter { item in
            item.first == nil && now.timeIntervalSince(attempted[item.id] ?? .distantPast) > 6 * 3600
        }
        guard !pending.isEmpty else { return }
        do { try await Task.sleep(for: .seconds(5)) } catch { return }
        let ids = Set(candidates.map(\.id))
        attempted = attempted.filter { ids.contains($0.key) }
        var found = fetched.filter { ids.contains($0.key) }
        for item in pending {
            guard !Task.isCancelled, owner == current, ContinueWatchingMetadata.Owner.current == current else { return }
            let meta = await ContinueWatchingMetadata.loadAddonMeta(mediaType: "series", itemID: item.id)
            guard !Task.isCancelled, owner == current, ContinueWatchingMetadata.Owner.current == current else { return }
            attempted[item.id] = now
            if let first = meta?.videos?.first(where: { $0.season == 1 && $0.episode == 1 }) {
                found[item.id] = first
                if fetched[item.id] != first { fetched = found }
            }
        }
        if fetched != found { fetched = found }
    }
}

/// Home receives no more than 20 historical titles and 50 premiere candidates.
/// A released "next up" belongs with other playable titles, even at 0% progress.
struct NuvioContinueRows {
    let main: [WatchHistoryEntry]
    let upcoming: [WatchHistoryEntry]
    let episodes: [String: Video]
    let nextChange: Date?
    private static let window: TimeInterval = 7 * 86400

    init(history: [WatchHistoryEntry], preferences: HomePreferences,
         candidates: [NuvioPremiereCandidate], fetched: [String: Video], now: Date = Date()) {
        var entries = history
        var episodes: [String: Video] = [:]
        var releases: [String: Date] = [:]
        var boundary: Date?
        func schedule(_ date: Date) {
            guard date > now else { return }
            boundary = min(boundary ?? date, date)
        }
        for item in history where item.progress == 0 {
            if let date = homeReleaseDate(homeEpisode(item, preferences: preferences)?.released) {
                releases[item.id] = date
                schedule(date)
            }
        }
        if preferences.showPremieres && preferences.showContinueWatching && !candidates.isEmpty {
            var occupied = Set(history.map(\.itemID))
            var names = Set(history.map { Self.name($0.title) })
            for seed in candidates.prefix(50) {
                guard occupied.insert(seed.id).inserted, !names.contains(Self.name(seed.title)),
                      let first = seed.first ?? fetched[seed.id], let release = homeReleaseDate(first.released) else { continue }
                let time = release.timeIntervalSince(now)
                if preferences.showUnairedNextUp { schedule(release - Self.window) }
                schedule(release)
                schedule(release + Self.window + 1)
                guard time >= -Self.window, time <= (preferences.showUnairedNextUp ? Self.window : 0) else { continue }
                let key = WatchHistory.key(itemID: seed.id, season: 1, episode: 1)
                guard preferences.dismissedEntries[key] == nil else { continue }
                names.insert(Self.name(seed.title))
                let entry = WatchHistoryEntry(id: key, itemID: seed.id, mediaType: "series", title: seed.title,
                    poster: seed.poster, background: seed.background,
                    still: preferences.useEpisodeThumbnails ? first.thumbnail : nil,
                    updatedAt: release <= now ? release : Date(timeIntervalSince1970: 0), season: 1, episode: 1)
                entries.append(entry)
                releases[key] = release
                episodes[seed.id] = first
            }
        }
        let split = preferences.continueWatchingSort == .upcoming
        let releasedFirst = preferences.continueWatchingSort != .recent
        func unaired(_ row: WatchHistoryEntry) -> Bool {
            (releases[row.id] ?? .distantPast) > now
        }
        if releasedFirst || entries.count != history.count {
            entries.sort { lhs, rhs in
                if releasedFirst && unaired(lhs) != unaired(rhs) { return !unaired(lhs) }
                if releasedFirst && unaired(lhs), releases[lhs.id] != releases[rhs.id] {
                    return (releases[lhs.id] ?? .distantFuture) < (releases[rhs.id] ?? .distantFuture)
                }
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.id < rhs.id
            }
        }
        main = Array(entries.lazy.filter { !split || !unaired($0) }.prefix(WatchHistory.continueWatchingLimit))
        upcoming = split ? Array(entries.lazy.filter(unaired).prefix(WatchHistory.continueWatchingLimit)) : []
        self.episodes = episodes
        nextChange = boundary
    }

    private static func name(_ title: String) -> String {
        title.lowercased().filter { $0.isNumber || $0.isLetter }
    }
}
