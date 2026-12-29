import Foundation

// MARK: - Detail formatting
//
// 1:1 ports of the upstream detail helpers:
//  - RuntimeFormat.kt            -> runtimeMinutes / runtimeLabel
//  - MetaDetailsReleaseLine.kt   -> releaseLine (movies: year; series: "2019 -")
//  - core/format/ReleaseDateDisplay.kt -> releaseDate / releaseYear
//  - SeriesSeasonSupport.kt      -> seasonSortKey / groupedEpisodes
//  - DetailSeriesContent.kt `Int.label()` / `MetaVideo.episodeBadge()`

/// One season and its ordered episodes (`groupedEpisodesForDisplay` bucket).
struct SeasonGroup: Identifiable, Hashable, Sendable {
    let season: Int
    let episodes: [Video]
    var id: Int { season }
}

enum DetailFormatting {

    // MARK: Runtime (RuntimeFormat.kt)

    private static let hourMinuteColon = try? NSRegularExpression(pattern: "^\\s*(\\d+)\\s*:\\s*(\\d{1,2})\\s*$")
    private static let hourToken = try? NSRegularExpression(pattern: "(?i)(\\d+)\\s*h(?:ours?)?")
    private static let minuteToken = try? NSRegularExpression(pattern: "(?i)(\\d+)\\s*m(?:in(?:ute)?s?)?")
    private static let digitsOnly = try? NSRegularExpression(pattern: "^\\s*(\\d+)\\s*$")

    static func runtimeMinutes(_ raw: String?) -> Int? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        if let h = firstMatch(hourMinuteColon, value), let hours = Int(h.0), let minutes = Int(h.1) {
            guard hours <= (Int.max - minutes) / 60 else { return nil }
            return hours * 60 + minutes
        }
        let h = firstMatch(hourToken, value)?.0
        let m = firstMatch(minuteToken, value)?.0
        if h != nil || m != nil {
            guard let hours = Int(h ?? "0"), let minutes = Int(m ?? "0"),
                  hours <= (Int.max - minutes) / 60 else { return nil }
            return hours * 60 + minutes
        }
        if let d = firstMatch(digitsOnly, value)?.0 { return max(0, Int(d) ?? 0) }
        return nil
    }

    /// "102" -> "1h 42m", "45" -> "45m", "1:30" -> "1h 30m"; non-numeric passes through.
    static func runtimeLabel(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        guard let minutes = runtimeMinutes(value) else { return value }
        guard minutes > 0 else { return "" }
        let hours = minutes / 60, mins = minutes % 60
        if hours > 0 && mins > 0 { return "\(hours)h \(mins)m" }
        if hours > 0 { return "\(hours)h" }
        return "\(mins)m"
    }

    static func episodeRuntime(_ minutes: Int?) -> String? {
        guard let minutes, minutes > 0 else { return nil }
        let hours = minutes / 60, mins = minutes % 60
        if hours > 0 && mins > 0 { return "\(hours)h \(mins)m" }
        if hours > 0 { return "\(hours)h" }
        return "\(mins)m"
    }

    // MARK: Release year / line

    static func releaseYear(_ raw: String?) -> Int? {
        guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        if t.count == 4, let y = Int(t), (1000...9999).contains(y) { return y }
        let prefix = String(t.prefix(4))
        if prefix.count == 4, let y = Int(prefix), (1000...9999).contains(y) { return y }
        return nil
    }

    /// Movies -> "2019"; series -> "2019 -" (the upstream ended/returning range
    /// needs TMDB lastAirDate/status which the Stremio meta model does not carry).
    static func releaseLine(_ item: MediaItem) -> String? {
        let raw = item.releaseInfo?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let raw, !raw.isEmpty {
            if item.type == .series || item.type == .tv {
                if let year = releaseYear(raw) { return "\(year) -" }
                return raw
            }
            return releaseYear(raw).map(String.init) ?? raw
        }
        return item.year.map(String.init)
    }

    // MARK: Release date (episodes)

    private static let isoDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
    private static let displayDate: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }()

    static func releaseDate(_ raw: String?) -> String? {
        guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        if let date = isoDate.date(from: String(t.prefix(10))) { return displayDate.string(from: date) }
        return t
    }

    // MARK: Seasons / episodes

    /// SeriesSeasonSupport.seasonSortKey — Specials (<=0) sort last.
    static func seasonSortKey(_ season: Int?) -> Int {
        guard let season, season > 0 else { return Int.max }
        return season
    }

    static func normalizeSeason(_ season: Int?) -> Int {
        guard let season, season > 0 else { return 0 }
        return season
    }

    static func seasonLabel(_ season: Int) -> String {
        season <= 0 ? "Specials" : "Season \(season)"
    }

    static func episodeCode(season: Int?, episode: Int?, separator: String = "") -> String? {
        guard let season, let episode else { return nil }
        return "S\(season)\(separator)E\(episode)"
    }

    /// `MetaDetails.groupedEpisodesForDisplay()` — numbered videos grouped by
    /// season, sorted by (season, episode, released, title).
    static func groupedEpisodes(_ videos: [Video]?) -> [SeasonGroup] {
        let all = videos ?? []
        let numbered = all.filter { $0.season != nil || $0.episode != nil }
        let sorted = numbered.sorted { a, b in
            let ka = seasonSortKey(a.season), kb = seasonSortKey(b.season)
            if ka != kb { return ka < kb }
            let ea = a.episode ?? Int.max, eb = b.episode ?? Int.max
            if ea != eb { return ea < eb }
            let ra = a.released ?? "", rb = b.released ?? ""
            if ra != rb { return ra < rb }
            return (a.title ?? "") < (b.title ?? "")
        }
        var order: [Int] = []
        var map: [Int: [Video]] = [:]
        for video in sorted {
            let key = normalizeSeason(video.season)
            if map[key] == nil { order.append(key) }
            map[key, default: []].append(video)
        }
        return order.map { SeasonGroup(season: $0, episodes: map[$0] ?? []) }
    }

    // MARK: Private

    private static func firstMatch(_ regex: NSRegularExpression?, _ text: String) -> (String, String)? {
        guard let regex else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else { return nil }
        func group(_ i: Int) -> String? {
            guard i < match.numberOfRanges, let r = Range(match.range(at: i), in: text) else { return nil }
            return String(text[r])
        }
        return (group(1) ?? "", group(2) ?? "")
    }
}

enum DetailTimestamp {
    static func label(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return "0:00" }
        let value = Int(seconds)
        if value >= 3600 { return String(format: "%d:%02d:%02d", value / 3600, value / 60 % 60, value % 60) }
        return String(format: "%d:%02d", value / 60, value % 60)
    }
}
