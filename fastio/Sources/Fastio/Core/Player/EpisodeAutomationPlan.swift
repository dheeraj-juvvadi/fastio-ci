import Foundation

/// The key keeps series aliases together. Never use a translated title or a
/// matching episode number alone to associate a source with a download.
struct EpisodeAutomationKey: Hashable, Sendable {
    let show: String
    let season: Int
    let episode: Int

    init?(id: String?, type: String?, season: Int?, episode: Int?) {
        guard let id, Self.isSeries(id, type: type),
              let season, (1...999).contains(season),
              let episode, (1...9999).contains(episode) else { return nil }
        self.show = id
        self.season = season
        self.episode = episode
    }

    init?(_ item: DownloadItem) {
        self.init(id: item.itemID, type: item.mediaType, season: item.season, episode: item.episode)
    }

    static func isSeries(_ id: String, type: String?) -> Bool {
        (type == "series" || type == "tv") && !id.isEmpty && id.utf8.count <= 256
            && id == id.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var code: String { String(format: "S%02dE%02d", season, episode) }
}

struct EpisodeAutomationPreferences: Codable, Equatable, Sendable {
    /// Absent means off, 0 follows the whole show, positive follows just that
    /// season. Only opaque digests and season numbers cross the disk boundary.
    private(set) var follows: [String: Int] = [:]
    var betterCopies = false

    func scope(for show: String) -> Int? {
        guard let key = DownloadItem.identity(for: show) else { return nil }
        return follows[key]
    }

    mutating func follow(_ show: String, season: Int?) {
        guard let key = DownloadItem.identity(for: show),
              season.map({ (0...999).contains($0) }) ?? true else { return }
        follows[key] = season
    }

    mutating func removeUnavailable(keeping shows: [EpisodeAutomationShow]) {
        let keys = Set(shows.compactMap { DownloadItem.identity(for: $0.id) })
        follows = follows.filter { keys.contains($0.key) }
    }

    var valid: Bool {
        follows.allSatisfy { key, season in
            key.utf8.count == 64 && key.allSatisfy(\.isHexDigit) && (0...999).contains(season)
        }
    }
}

/// TorBox's documented do_regex field is a local draft only. Creating a
/// feed requires Pro (plan 2), a real feed URL and a separate account action.
/// https://api-docs.torbox.app/operations/add_rss_feed
struct EpisodeAutomationRSS: Equatable, Sendable {
    let include: String

    init?(name: String, season: Int) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (0...999).contains(season), title.utf8.count <= 256,
              title.contains(where: { $0.isLetter || $0.isNumber }),
              !title.contains("://"), !title.contains(where: \.isNewline) else { return nil }
        let words = title.split(whereSeparator: { $0.isWhitespace || "._-".contains($0) })
        let escaped = words.map { NSRegularExpression.escapedPattern(for: String($0)) }
            .joined(separator: #"[\s._-]+"#)
        let number = season == 0 ? #"0*[1-9][0-9]{0,2}"# : "0*\(season)"
        // Anchor the title. Require a standalone episode tag. A season pack,
        // special, sample or multi-episode release must not match the draft.
        include = #"(?i)^(?!.*\b(?:sample|trailer|extras?)\b)"# + escaped
            + #"[\s._-]+S"# + number + #"E0*[1-9][0-9]{0,3}(?![0-9]|[\s._-]*(?:S[0-9]+E|E)[0-9]|-[0-9])(?:$|[\s._-])"#
    }
}

struct EpisodeAutomationShow: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let type: MediaType
    let seasons: [Int]
    let scope: Int?
    let next: Video?
    let downloaded: [Video]
    var filter: EpisodeAutomationRSS? { scope.flatMap { EpisodeAutomationRSS(name: name, season: $0) } }
}

enum EpisodeAutomationPlanner {
    /// Follow only explicit choices. A Library save, watch or existing
    /// download supplies a choice in the menu, never consent to follow it.
    static func shows(_ media: CloudProfileMedia, downloads: [DownloadItem],
                      preferences: EpisodeAutomationPreferences, now: Date,
                      calendar: Calendar = .current) -> [EpisodeAutomationShow] {
        var titles: [String: (String, MediaType)] = [:]
        var seasons: [String: Set<Int>] = [:]
        var seen = Set<EpisodeAutomationKey>()
        var downloaded = Set<EpisodeAutomationKey>()
        var finished = Set<String>()
        func add(_ id: String, _ type: String?, _ name: String, season: Int? = nil) {
            guard EpisodeAutomationKey.isSeries(id, type: type), !name.isEmpty else { return }
            if titles[id] == nil { titles[id] = (name, type == "tv" ? .tv : .series) }
            if let season, (1...999).contains(season) { seasons[id, default: []].insert(season) }
        }
        for item in media.saved { add(item.id, item.type, item.name) }
        for entry in media.history where entry.watched || entry.positionSeconds > 0 || entry.progress > 0 {
            add(entry.itemID, entry.mediaType, entry.title, season: entry.season)
            if let key = EpisodeAutomationKey(id: entry.itemID, type: entry.mediaType,
                                              season: entry.season, episode: entry.episode) {
                seen.insert(key)
            }
        }
        for mark in media.watched where EpisodeAutomationKey.isSeries(mark.itemID, type: mark.type) {
            add(mark.itemID, mark.type, mark.name, season: mark.season)
            if mark.season == nil && mark.episode == nil { finished.insert(mark.itemID) }
            if let key = EpisodeAutomationKey(id: mark.itemID, type: mark.type,
                                              season: mark.season, episode: mark.episode) {
                seen.insert(key)
            }
        }
        // Imported watch histories can be sparse. A viewer already at S3E8
        // should not be sent back to an absent S1E1. A deliberately selected
        // earlier season has its own independent progress.
        var through: [String: [Int: Int]] = [:]
        for key in seen {
            let prior = through[key.show]?[key.season] ?? 0
            through[key.show, default: [:]][key.season] = max(prior, key.episode)
        }
        for item in downloads {
            guard let key = EpisodeAutomationKey(item) else { continue }
            add(key.show, item.mediaType, item.title, season: key.season)
            seen.insert(key)
            if preferences.betterCopies, item.state == .completed, item.bytesReceived > 0,
               let height = EpisodeAutomationSource.resolution(item.subtitle), height < 2160 {
                downloaded.insert(key)
            }
        }
        var result: [EpisodeAutomationShow] = []
        for (id, original) in titles {
            if Task.isCancelled { return [] }
            let scope = preferences.scope(for: id)
            let metadata = media.series[id].flatMap { item in
                item.id == id && EpisodeAutomationKey.isSeries(id, type: item.type.rawValue) ? item : nil
            }
            var choices = seasons[id] ?? []
            if let scope, scope > 0 { choices.insert(scope) }
            let latestSeason = scope == 0 ? through[id]?.keys.max() : scope
            let latestNumber = latestSeason.flatMap { through[id]?[$0] } ?? 0
            var next: Video?
            var saved: [Video] = []
            var included = Set<String>()
            for video in metadata?.videos ?? [] {
                guard !video.id.isEmpty,
                      let key = EpisodeAutomationKey(id: id, type: original.1.rawValue,
                                                     season: video.season, episode: video.episode) else { continue }
                let parsed = Video.parseID(video.id)
                if let season = parsed.season, let episode = parsed.episode,
                   season != key.season || episode != key.episode { continue }
                choices.insert(key.season)
                if downloaded.contains(key), included.insert(video.id).inserted { saved.append(video) }
                guard let scope, scope == 0 || scope == key.season, !seen.contains(key), !finished.contains(id),
                      (key.season, key.episode) > (latestSeason ?? 0, latestNumber),
                      let date = LibraryReleaseDates.parse(video.released, calendar: calendar), date <= now else { continue }
                if let current = next, (current.season ?? 0, current.episode ?? 0) <= (key.season, key.episode) {
                    continue
                }
                next = video
            }
            result.append(.init(id: id, name: metadata?.name ?? original.0, type: metadata?.type ?? original.1,
                                seasons: choices.sorted(), scope: scope, next: next, downloaded: saved))
        }
        return result.sorted {
            if ($0.scope == nil) != ($1.scope == nil) { return $0.scope != nil }
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}
