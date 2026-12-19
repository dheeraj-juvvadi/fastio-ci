import Foundation

struct CloudProfileMedia: Sendable {
    var saved: [LibraryItem] = []
    var series: [String: MediaItem] = [:]
    var watched: [WatchedItem] = []
    var history: [WatchHistoryEntry] = []
}

/// Keep media matching local to the active profile. A filename is useful
/// for display and search, but is never by itself evidence of completion.
struct CloudRelease: Sendable {
    let title: String
    let year: Int?
    let season: Int?
    let resolution: String?
    let imdb: String?

    init(_ raw: String) {
        let name = String(raw.prefix(1024)).replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: ".", with: " ")
        let show = name.firstMatch(of: #/(?i)\b(?:s(?:eason)?[ -]?([0-9]{1,3})(?:[ -]?e[0-9]+)?|([0-9]{1,2})x[0-9]{1,3})\b/#)
        season = (show?.1 ?? show?.2).flatMap { Int($0) }
        let resolutionMatch = name.firstMatch(of: #/(?i)\b(2160p|1080p|720p|480p|4K|UHD)\b/#)
        resolution = resolutionMatch.map { String($0.1) }
        let id = name.firstMatch(of: #/(?i)\b(tt[0-9]{7,10})\b/#)
        imdb = id.map { $0.1.lowercased() }
        let date = name.matches(of: #/\b((?:19|20)[0-9]{2})\b/#).first {
            name[..<$0.range.lowerBound].contains { $0.isLetter || $0.isNumber }
        }
        year = date.flatMap { Int($0.1) }
        let suffix = name.firstMatch(of: #/(?i)\b(?:blu[ -]?ray|web[ -]?dl|webrip|remux|hdtv|x26[45]|hevc|mkv|mp4|avi|webm|mov|m4v)\b/#)
        let cuts = [date?.range.lowerBound, show?.range.lowerBound, resolutionMatch?.range.lowerBound,
                    id?.range.lowerBound, suffix?.range.lowerBound].compactMap { $0 }
        let prefix = name[..<(cuts.min() ?? name.endIndex)].trimmingCharacters(in: CharacterSet(charactersIn: " -_([{"))
        title = prefix.isEmpty ? name : prefix.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func normalized(_ title: String) -> String {
        title.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }
}

struct CloudProfileIndex: Sendable {
    private struct Card: Sendable {
        let id: String
        let series: Bool
        var title: String
        var year: Int?
        var poster: String?
        var background: String?
        var runtime: String?
    }
    struct Match: Sendable {
        var title: String
        var show: Bool
        var season: Int?
        var year: Int?
        var poster: URL?
        var backdrop: URL?
        var runtime: String?
        var watched: Date?
    }

    private var byTitle: [String: [Card]] = [:]
    private var byIMDB: [String: [Card]] = [:]
    private var completed: [String: Date] = [:]
    private var incomplete = Set<String>()

    init(_ profile: CloudProfileMedia) {
        var cards: [String: Card] = [:]
        func add(_ item: MediaItem) {
            guard !item.id.isEmpty, !item.name.isEmpty, item.type != .channel else { return }
            let series = item.type == .series || item.type == .tv
            let key = (series ? "s:" : "m:") + item.id
            var card = cards[key] ?? Card(id: item.id, series: series, title: item.name)
            card.poster = card.poster ?? item.poster
            card.background = card.background ?? item.background
            card.year = card.year ?? item.year ?? item.releaseInfo.flatMap { Int($0.prefix(4)) }
            card.runtime = card.runtime ?? item.runtime
            cards[key] = card
        }
        for item in profile.saved { add(item.mediaItem) }
        for item in profile.series.values { add(item) }
        for mark in profile.watched {
            add(mark.mediaItem)
            let key = Self.key(mark.itemID, series: watchedTypeAliases(mark.type).contains("series"),
                               season: mark.season, episode: mark.episode)
            completed[key] = max(completed[key] ?? .distantPast, mark.markedAt)
        }
        for entry in profile.history {
            var media = entry.mediaItem
            media.background = entry.background ?? entry.still
            add(media)
            let key = Self.key(entry.itemID, series: watchedTypeAliases(entry.mediaType).contains("series"),
                               season: entry.season, episode: entry.episode)
            if entry.isEffectivelyCompleted {
                completed[key] = max(completed[key] ?? .distantPast, entry.updatedAt)
            } else {
                incomplete.insert(key)
            }
        }
        for card in cards.values {
            byTitle[CloudRelease.normalized(card.title), default: []].append(card)
            if let imdb = IDParser.imdb(from: card.id) { byIMDB[imdb.lowercased(), default: []].append(card) }
        }
    }

    private static func key(_ id: String, series: Bool, season: Int?, episode: Int?) -> String {
        watchedKey(type: series ? "series" : "movie", id: id, season: season, episode: episode)
    }

    func match(_ item: LibraryCloudItem, release: CloudRelease, videos: [LibraryCloudFile]) -> Match {
        let tag = videos.first.flatMap { DebridFilePicker.episodeTag(in: $0.path ?? $0.name) }
        let season = release.season ?? tag?.season
        let candidates = release.imdb.map { byIMDB[$0] ?? [] } ?? byTitle[CloudRelease.normalized(release.title)] ?? []
        let matches = candidates.filter { card in
            if season != nil && !card.series { return false }
            if let year = release.year, let other = card.year, year != other { return false }
            return true
        }
        let card = matches.count == 1 ? matches.first : nil
        var result = Match(title: card?.title ?? release.title, show: season != nil || card?.series == true,
                           season: season, year: card?.year ?? release.year,
                           poster: card?.poster.flatMap(Self.artwork),
                           backdrop: card?.background.flatMap(Self.artwork), runtime: card?.runtime)
        if let card, item.ready, !item.occupiesSlot, !item.activity.inQueue, item.remoteID != nil,
           !item.files.contains(where: \.infected), !videos.isEmpty {
            result.watched = watchedDate(item, card: card, release: release, videos: videos)
        }
        return result
    }

    private static func artwork(_ raw: String) -> URL? {
        guard let url = CloudLibraryClient.mediaURL(raw), url.user == nil, url.password == nil else { return nil }
        return url
    }

    private func watchedDate(_ item: LibraryCloudItem, card: Card, release: CloudRelease,
                             videos: [LibraryCloudFile]) -> Date? {
        // For cleanup require a stable catalogue match. Only known sidecars
        // may accompany the videos, never arbitrary documents or archives.
        let sidecars = ["srt", "sub", "vtt", "ass", "ssa", "idx", "nfo"]
        guard item.files.allSatisfy({ $0.isVideo || sidecars.contains(($0.name as NSString).pathExtension.lowercased()) }),
              !item.files.contains(where: { $0.isVideo && ($0.isSample || $0.size == 0 || $0.providerID == nil) }),
              !card.id.isEmpty, item.activity.hasProviderID, item.activity.created != nil || item.hash?.isEmpty == false
        else { return nil }
        let exactID = release.imdb != nil && release.imdb == IDParser.imdb(from: card.id)?.lowercased()
        if !card.series {
            guard videos.count == 1, exactID || (card.year != nil && release.year == card.year) else { return nil }
            let file = CloudRelease(videos[0].name)
            guard file.year == nil || file.year == card.year,
                  file.imdb == nil || file.imdb == IDParser.imdb(from: card.id)?.lowercased(),
                  CloudRelease.normalized(file.title) == CloudRelease.normalized(card.title) else { return nil }
            let key = Self.key(card.id, series: false, season: nil, episode: nil)
            return incomplete.contains(key) ? nil : completed[key]
        }
        var seen = Set<String>()
        var latest: Date?
        for video in videos {
            guard let tag = DebridFilePicker.episodeTag(in: video.path ?? video.name),
                  tag.season > 0, tag.episode > 0, !tag.combined,
                  release.season == nil || release.season == tag.season,
                  CloudRelease.normalized(CloudRelease(video.name).title) == CloudRelease.normalized(card.title)
            else { return nil }
            let key = Self.key(card.id, series: true, season: tag.season, episode: tag.episode)
            guard seen.insert(key).inserted, !incomplete.contains(key), let date = completed[key] else { return nil }
            latest = max(latest ?? .distantPast, date)
        }
        return latest
    }
}

struct CloudTidy: Equatable, Sendable {
    struct Group: Identifiable, Equatable, Sendable {
        let name: String
        let ids: [String]
        var id: String { name.lowercased() }
    }
    var groups: [Group] = []
    var watchedIDs: [String] = []
    var eligibleIDs = Set<String>()
    var eligibleBytes: Int64?
    static let gracePeriod: TimeInterval = 7 * 24 * 3600

    static func tagName(_ raw: String) -> String? {
        let banned = CharacterSet(charactersIn: "<>:\"/\\|?*").union(.controlCharacters)
        let name = raw.components(separatedBy: banned).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        return !name.isEmpty && name.count < 200 ? name : nil
    }

    init() {}

    init(jobs: [CloudJob], now: Date) {
        var tags: [String: (name: String, ids: [String])] = [:]
        var total = CloudByteTotal()
        for job in jobs {
            let item = job.item
            guard item.ready, !item.occupiesSlot, item.remoteID != nil,
                  item.activity.created != nil || item.hash?.isEmpty == false else { continue }
            if job.media.show, let name = Self.tagName(job.media.title), let existing = item.activity.tags,
               !existing.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                tags[name.lowercased(), default: (name, [])].ids.append(job.id)
            }
            // A newly added replacement must not inherit an older completion
            // mark. Without an addition time we cannot apply this safeguard.
            if let watched = job.media.watched, let created = item.activity.created, created <= watched,
               now.timeIntervalSince(watched) >= Self.gracePeriod {
                watchedIDs.append(job.id)
                eligibleIDs.insert(job.id)
                total.add(job.size)
            }
        }
        eligibleBytes = total.bytes
        groups = tags.values.map { Group(name: $0.name, ids: $0.ids) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
