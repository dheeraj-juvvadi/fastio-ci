import CryptoKit
import Foundation

public struct ReleaseName: Hashable, Sendable {
    public let title: String
    public let year: Int?
    public let season: Int?
    public let episode: Int?
    public let premium: Bool

    public init?(_ name: String) {
        let lower = name.lowercased()
        guard !lower.contains(/\.(dmg|exe|msi|pkg|rar|zip|7z|apk|iso)(?:$|\s)/),
              !lower.contains(/\b(repack[- ]fitgirl|fitgirl|dodi repack|crackfix|nintendo switch|macos app|steamrip)\b/),
              !lower.contains(/^\s*[a-f0-9]{24,}\s*$/) else { return nil }
        let withoutSite = name.replacingOccurrences(of: #"(?i)^\s*(?:www\.)[a-z0-9.-]+\s+-\s+"#, with: "", options: .regularExpression)
        let withoutGroup = withoutSite.replacingOccurrences(of: #"^\s*\[[^\]]{1,28}\]\s*"#, with: "", options: .regularExpression)
        let spaced = withoutGroup.replacingOccurrences(of: "[._]+", with: " ", options: .regularExpression)
        let premium = spaced.lowercased().contains(/\b(imax|remux|dolby[ -]*vision|dv|dovi)\b/)
        let episodeMatch = spaced.firstMatch(of: /(?i)\bS(\d{1,2})(?:\s*E(\d{1,3}))?\b/)
        let writtenSeason = spaced.firstMatch(of: /(?i)\bSeason\s+(\d{1,2})\b/)
        let packageEpisode = spaced.firstMatch(of: /(?i)\b(?:episode|ep)\s*(\d{1,3})\b/)
        let season = episodeMatch.flatMap { Int($0.1) } ?? writtenSeason.flatMap { Int($0.1) }
        let episode = episodeMatch?.2.flatMap { Int($0) } ?? packageEpisode.flatMap { Int($0.1) }
        let current = Calendar(identifier: .gregorian).component(.year, from: .now)
        let yearMatches = spaced.matches(of: /\b(19\d{2}|20\d{2})\b/).filter { match in
            match.range.lowerBound > spaced.startIndex && (Int(match.1) ?? 0) <= current + 3
        }
        let technical = spaced.firstMatch(of: /(?i)\b(2160p|1080[pi]|720p|480p|4k|8k|web[ -]?(dl|rip)|blu[ -]?ray|hdtv|dvdrip|hdrip|remux|x26[45]|h26[45]|hevc|h264|mkv|mp4)\b/)
        let yearMatch = yearMatches.last { match in
            technical.map { match.range.lowerBound < $0.range.lowerBound } ?? true
        }
        let end = [yearMatch?.range.lowerBound, episodeMatch?.range.lowerBound, technical?.range.lowerBound,
                   writtenSeason?.range.lowerBound, packageEpisode?.range.lowerBound]
            .compactMap { $0 }.min() ?? spaced.endIndex
        let raw = spaced[..<end].replacingOccurrences(of: #"^\s*\[[^\]]+\]\s*"#, with: "", options: .regularExpression)
        let title = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "([])-_")))
        guard title.count >= 2, title.count <= 140, title.rangeOfCharacter(from: .letters) != nil,
              yearMatch != nil || episodeMatch != nil || technical != nil || writtenSeason != nil ||
                packageEpisode != nil || lower.hasSuffix(".mov") || title.split(separator: " ").count >= 2 else { return nil }
        self.title = title
        self.year = yearMatch.flatMap { Int($0.1) }
        self.season = season
        self.episode = episode
        self.premium = premium
    }
}

struct HistoryEntry: Decodable {
    let id: String?
    let itemID: String
    let mediaType: String?
    let title: String?
    let poster: String?
    let background: String?
    let positionSeconds: Double?
    let durationSeconds: Double?
    let updatedAt: String
    let watched: Bool?
    let remoteProgressPercent: Double?
    let season: Int?
    let episode: Int?

    var kind: TitleID.Kind { mediaType == "series" ? .tv : .movie }
    var fraction: Double {
        if let durationSeconds, durationSeconds > 0 { return bounded((positionSeconds ?? 0) / durationSeconds) }
        return bounded((remoteProgressPercent ?? 0) / 100)
    }

    var complete: Bool {
        if watched == true { return true }
        if let durationSeconds, durationSeconds > 0 { return durationSeconds >= 121 && fraction >= 0.9 }
        return (remoteProgressPercent ?? 0) >= 90
    }
}

struct WatchStats: Decodable {
    struct Finish: Decodable {
        let day: String
        let itemID: String
        let mediaKey: String
    }
    struct Slice: Decodable {
        let day: String
        let itemID: String
        let hour: Int
        let seconds: Double
    }
    let finishes: [Finish]
    let slices: [Slice]
}

struct TorBoxEntry: Decodable {
    let name: String
    let created_at: String
    let cached: Bool?
}

public struct ImportSummary: Codable, Sendable {
    public var profiles: [String: Int] = [:]
    public var unmatchedHistory = 0
    public var torboxMedia = 0
    public var unmatchedTorbox = 0
    public var letterboxdEvents = 0
    public var issues: [String] = []
}

public struct EnrichmentSummary: Codable, Sendable {
    public var titles = 0
    public var detailed = 0
    public var releaseCandidates = 0
    public var craftCandidates = 0
    public var communities = 0
    public var trends = 0
    public var issues: [String] = []
}

public struct DataPipeline: Sendable {
    let http: CachedHTTP
    let store: RecsStore

    public init(store: RecsStore, cache: URL, tmdbKey: URL, nightlyBudget: Int = 300, tmdbCounter: URL? = nil,
                tmdbBearerToken: String? = nil) {
        self.store = store
        self.http = CachedHTTP(root: cache, keyFile: tmdbKey, limit: nightlyBudget, tmdbCounter: tmdbCounter,
                               tmdbBearerToken: tmdbBearerToken)
    }

    public func usage() async -> RequestUsage { await http.counters() }

    public func ingest(directory: URL, personalProfile: String?, letterboxdUser: String? = nil,
                       letterboxdExport: URL? = nil, timezone: TimeZone = .current) async throws -> ImportSummary {
        let historyFolder = directory.appending(path: "history")
        let files = try FileManager.default.contentsOfDirectory(at: historyFolder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        let decoder = JSONDecoder()
        let tmdb = TMDB(http: http)
        var summary = ImportSummary()
        var resolved = [String: Title]()
        var titles = [TitleID: Title]()
        var missing = Set<String>()
        var personalRatings = [LetterboxdEntry]()

        if let user = letterboxdUser, personalProfile != nil {
            let letterboxd = Letterboxd(http: http, tmdb: tmdb)
            do { personalRatings = try await letterboxd.history(user) }
            catch { summary.issues.append("Letterboxd history: \(error)") }
        }
        if let letterboxdExport, personalProfile != nil {
            personalRatings += try Letterboxd.csvExport(at: letterboxdExport)
        }
        let publicTitles = Dictionary(grouping: personalRatings.compactMap { entry in entry.id.map { ($0, entry) } }) {
            TMDB.normalized($0.1.name)
        }
        var timestamp = Calendar(identifier: .gregorian)
        timestamp.timeZone = timezone

        for file in files {
            let profile = file.deletingPathExtension().lastPathComponent
            let rows = try decoder.decode([HistoryEntry].self, from: Data(contentsOf: file))
            var events = [Event]()
            for row in rows {
                guard let at = parseDate(row.updatedAt) else { continue }
                let key = "\(row.kind.rawValue):\(row.itemID)"
                if resolved[key] == nil && !missing.contains(key) {
                    var found: Title?
                    if let id = TitleID(reference: row.itemID, defaultKind: row.kind) {
                        found = Title(id: id, name: row.title ?? row.itemID)
                    } else {
                        let imdb = row.itemID.hasPrefix("imdb:") ? String(row.itemID.dropFirst(5)) : row.itemID
                        if imdb.wholeMatch(of: /tt\d+/) != nil {
                            found = try? await tmdb.find(imdb, kind: row.kind)
                        }
                    }
                    if found == nil, let name = row.title {
                        let matches = publicTitles[TMDB.normalized(name)] ?? []
                        let ids = Set(matches.map(\.0))
                        if ids.count == 1, let id = ids.first, id.kind == row.kind { found = Title(id: id, name: name) }
                    }
                    if var found {
                        found.poster = found.poster ?? row.poster
                        found.backdrop = found.backdrop ?? row.background
                        resolved[key] = found
                        titles[found.id] = found
                    } else {
                        missing.insert(key)
                    }
                }
                guard let title = resolved[key] else { continue }
                let prefix = "history:\(row.id ?? row.itemID):\(row.updatedAt)"
                var event = Event(key: prefix, profile: profile, title: title.id, date: at, source: .history,
                                  signal: row.complete ? .finish : .progress, value: row.complete ? 1 : row.fraction)
                event.season = row.season
                event.episode = row.episode
                event.durationSeconds = row.durationSeconds
                event.timezoneOffsetMinutes = timezone.secondsFromGMT(for: at) / 60
                events.append(event)
            }
            let statsFile = directory.appending(path: "stats").appending(path: file.lastPathComponent)
            if FileManager.default.fileExists(atPath: statsFile.path) {
                let stats = try decoder.decode(WatchStats.self, from: Data(contentsOf: statsFile))
                let byID = Dictionary(grouping: rows, by: \.itemID)
                for finish in stats.finishes {
                    guard let row = byID[finish.itemID]?.first,
                          let title = resolved["\(row.kind.rawValue):\(row.itemID)"],
                          let at = localDate(finish.day, hour: 23, calendar: timestamp) else { continue }
                    let duplicate = events.contains { $0.title == title.id && $0.signal == .finish
                        && timestamp.isDate($0.date, inSameDayAs: at) && ($0.episode == nil || finish.mediaKey == "\(row.itemID):\($0.season ?? 0):\($0.episode ?? 0)") }
                    if duplicate { continue }
                    var event = Event(key: "stats:finish:\(finish.day):\(finish.mediaKey)", profile: profile,
                                      title: title.id, date: at, source: .stats, signal: .finish)
                    let parts = finish.mediaKey.split(separator: ":")
                    if parts.count >= 3 {
                        event.season = Int(parts[parts.count - 2])
                        event.episode = Int(parts[parts.count - 1])
                    }
                    events.append(event)
                }
                for slice in stats.slices {
                    guard let row = byID[slice.itemID]?.first, let title = resolved["\(row.kind.rawValue):\(row.itemID)"],
                          let at = localDate(slice.day, hour: slice.hour, calendar: timestamp) else { continue }
                    var event = Event(key: "stats:slice:\(slice.day):\(slice.hour):\(slice.itemID)", profile: profile,
                                      title: title.id, date: at, source: .stats, signal: .watchTime, value: slice.seconds)
                    event.timezoneOffsetMinutes = timezone.secondsFromGMT(for: at) / 60
                    events.append(event)
                }
            }
            try await store.record(events)
            summary.profiles[profile] = events.count
        }
        summary.unmatchedHistory = missing.count
        try await store.save(titles: Array(titles.values))
        guard let profile = personalProfile else { return summary }

        let knownByName = Dictionary(grouping: titles.values, by: { TMDB.normalized($0.name) })
        var torboxCache = [String: Title?]()
        var personalTitles = [TitleID: Title]()
        let lb = Letterboxd(http: http, tmdb: tmdb)
        let events = await lb.events(personalRatings, profile: profile, known: knownByName)
        for title in events.titles { personalTitles[title.id] = title }
        try await store.record(events.events)
        summary.letterboxdEvents = events.events.count
        let torbox = directory.appending(path: "torbox-library-recent200.json")
        if FileManager.default.fileExists(atPath: torbox.path) {
            let entries = try decoder.decode([TorBoxEntry].self, from: Data(contentsOf: torbox))
            var intent = [Event]()
            for entry in entries {
                guard let release = ReleaseName(entry.name), let at = parseDate(entry.created_at) else { continue }
                summary.torboxMedia += 1
                let name = TMDB.normalized(release.title)
                let key = "\(name):\(release.year ?? 0):\(release.season != nil)"
                let found: Title?
                if let cached = torboxCache[key] { found = cached }
                else {
                    let matching = (knownByName[name] ?? []) + personalTitles.values.filter { TMDB.normalized($0.name) == name }
                    let kind: TitleID.Kind? = release.season == nil && release.episode == nil ? nil : .tv
                    found = matching.sorted { $0.id < $1.id }.first {
                        (kind == nil || $0.id.kind == kind) &&
                            (release.year == nil || $0.release == nil || $0.release.map { timestamp.component(.year, from: $0) } == release.year)
                    }
                    if found == nil {
                        let searched = try? await tmdb.search(release.title, year: release.year, kind: kind)
                        torboxCache[key] = .some(searched)
                    } else {
                        torboxCache[key] = .some(found)
                    }
                }
                guard let title = torboxCache[key] ?? found else { summary.unmatchedTorbox += 1; continue }
                let releaseKey = SHA256.hash(data: Data(entry.name.utf8)).prefix(12).map { String(format: "%02x", Int($0)) }.joined()
                var event = Event(key: "torbox:\(entry.created_at):\(releaseKey)", profile: profile, title: title.id, date: at,
                                  source: .torbox, signal: .intent)
                event.season = release.season
                event.episode = release.episode
                event.premium = release.premium
                event.cached = entry.cached
                intent.append(event)
                if personalTitles[title.id] == nil { personalTitles[title.id] = title }
            }
            try await store.record(intent)
        }
        try await store.save(titles: Array(personalTitles.values))
        summary.profiles[profile, default: 0] += summary.letterboxdEvents + summary.torboxMedia - summary.unmatchedTorbox
        return summary
    }
}

private func localDate(_ day: String, hour: Int, calendar: Calendar) -> Date? {
    guard let parsed = parseDate(day) else { return nil }
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = .gmt
    var parts = utc.dateComponents([.year, .month, .day], from: parsed)
    parts.hour = min(23, max(0, hour))
    return calendar.date(from: parts)
}
