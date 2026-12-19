import Foundation

// MARK: - Viewing statistics
//
// Pure projections of the ledger and the watch history. Figures come in two
// kinds that are never mixed: time, which the ledger counted, and state, which
// the history knows right now (in progress, marked watched).

enum StatsPeriod: Hashable, Sendable {
    case month(year: Int, month: Int)
    case year(Int)

    static func current(_ now: Date = Date(), calendar: Calendar = .current) -> StatsPeriod {
        .month(year: calendar.component(.year, from: now), month: calendar.component(.month, from: now))
    }

    /// "2026-12" or "2026".
    init?(_ text: String) {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
        guard let year = parts.first ?? nil, (1900...9999).contains(year) else { return nil }
        if parts.count == 1 { self = .year(year); return }
        guard parts.count == 2, let month = parts[1], (1...12).contains(month) else { return nil }
        self = .month(year: year, month: month)
    }

    var id: String {
        switch self {
        case .month(let year, let month): return String(format: "%04d-%02d", year, month)
        case .year(let year): return String(format: "%04d", year)
        }
    }

    var year: Int {
        switch self { case .month(let year, _), .year(let year): return year }
    }

    func offset(_ by: Int) -> StatsPeriod {
        switch self {
        case .year(let year): return .year(year + by)
        case .month(let year, let month):
            let index = year * 12 + (month - 1) + by
            return .month(year: Int((Double(index) / 12).rounded(.down)), month: ((index % 12) + 12) % 12 + 1)
        }
    }

    func interval(_ calendar: Calendar) -> DateInterval {
        switch self {
        case .year(let year):
            return calendar.dateInterval(of: .year, for: calendar.date(from: DateComponents(year: year, month: 6))!)!
        case .month(let year, let month):
            return calendar.dateInterval(of: .month, for: calendar.date(from: DateComponents(year: year, month: month, day: 10))!)!
        }
    }

    func title(_ calendar: Calendar) -> String {
        switch self {
        case .year(let year): return String(year)
        case .month(let year, let month): return "\(calendar.standaloneMonthSymbols[month - 1]) \(year)"
        }
    }
}

struct ViewingStats: Equatable, Sendable {
    struct Column: Identifiable, Equatable, Sendable {
        /// A day key, or "2026-03" for a month of a year.
        let id: String
        let label: String
        let start: Date
        var seconds: Double = 0
        /// Largest first; their seconds add up to the column's.
        var titles: [Title] = []
        var isFuture = false
        /// Before counting began: unknown, which is not the same as nothing.
        var isUncounted = false
    }

    struct Title: Identifiable, Equatable, Sendable {
        let id: String
        let mediaType: String
        var name: String
        var poster: String?
        var seconds: Double
        var episodes: Int
        var finished: Int
    }

    enum Coverage: Equatable, Sendable {
        case full
        /// Counting began part-way through the period.
        case partial(since: Date)
        /// The whole period is before counting began.
        case none(since: Date)
    }

    var period: StatsPeriod
    var coverage: Coverage
    var seconds: Double = 0
    var movieSeconds: Double = 0
    var episodeSeconds: Double = 0
    var columns: [Column] = []
    var titles: [Title] = []
    var hours = [Double](repeating: 0, count: 24)
    var activeDays = 0
    var finishedMovies = 0
    var finishedEpisodes = 0

    var busiest: Column? { columns.filter { $0.seconds > 0 }.max { $0.seconds < $1.seconds } }
    /// Too little to call a pattern; the page shows the figures without one.
    var isSparse: Bool { seconds < 3600 || activeDays < 3 }

    static func dayKey(_ parts: DateComponents) -> String {
        String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    static func make(period: StatsPeriod, document: ViewingDocument, now: Date = Date(),
                     calendar: Calendar = .current) -> ViewingStats {
        let interval = period.interval(calendar)
        let since = document.since
        let coverage: Coverage = since >= interval.end ? .none(since: since)
            : (since > interval.start ? .partial(since: since) : .full)
        var stats = ViewingStats(period: period, coverage: coverage)

        let byMonth: Bool
        let prefix: String
        switch period {
        case .year(let year): byMonth = true; prefix = String(format: "%04d-", year)
        case .month: byMonth = false; prefix = period.id + "-"
        }
        let slices = document.slices.filter { $0.day.hasPrefix(prefix) && $0.seconds.isFinite && $0.seconds > 0 }
        let finishes = document.finishes.filter { $0.day.hasPrefix(prefix) }

        var columns: [Column] = []
        var cursor = interval.start
        while cursor < interval.end {
            let parts = calendar.dateComponents([.year, .month, .day], from: cursor)
            let key = byMonth ? String(dayKey(parts).prefix(7)) : dayKey(parts)
            let next = calendar.date(byAdding: byMonth ? .month : .day, value: 1, to: cursor) ?? interval.end
            columns.append(Column(id: key,
                label: byMonth ? calendar.shortStandaloneMonthSymbols[(parts.month ?? 1) - 1] : String(parts.day ?? 0),
                start: cursor, isFuture: cursor > now, isUncounted: next <= since))
            cursor = next
        }

        var perColumn: [String: [String: Title]] = [:]
        var overall: [String: Title] = [:]
        var episodeKeys: [String: Set<String>] = [:]
        var columnEpisodes: [String: Set<String>] = [:]
        var days = Set<String>()
        for slice in slices {
            let column = byMonth ? String(slice.day.prefix(7)) : slice.day
            stats.seconds += slice.seconds
            if slice.isEpisode || slice.mediaType != MediaType.movie.rawValue { stats.episodeSeconds += slice.seconds }
            else { stats.movieSeconds += slice.seconds }
            if stats.hours.indices.contains(slice.hour) { stats.hours[slice.hour] += slice.seconds }
            days.insert(slice.day)
            if slice.isEpisode {
                episodeKeys[slice.itemID, default: []].insert(slice.mediaKey)
                columnEpisodes[column + "/" + slice.itemID, default: []].insert(slice.mediaKey)
            }
            func add(_ table: inout [String: Title]) {
                var row = table[slice.itemID] ?? Title(id: slice.itemID, mediaType: slice.mediaType, name: slice.title,
                                                       poster: slice.poster, seconds: 0, episodes: 0, finished: 0)
                row.seconds += slice.seconds
                row.name = slice.title
                row.poster = slice.poster ?? row.poster
                table[slice.itemID] = row
            }
            add(&overall)
            add(&perColumn[column, default: [:]])
        }
        func sorted(_ rows: [String: Title]) -> [Title] {
            rows.values.sorted { $0.seconds == $1.seconds ? $0.id < $1.id : $0.seconds > $1.seconds }
        }
        for index in columns.indices {
            let id = columns[index].id
            let rows = sorted(perColumn[id] ?? [:]).map { row in
                var row = row
                row.episodes = columnEpisodes[id + "/" + row.id]?.count ?? 0
                return row
            }
            columns[index].titles = rows
            columns[index].seconds = rows.reduce(0) { $0 + $1.seconds }
        }
        let finishedByItem = Dictionary(grouping: finishes, by: \.itemID)
        stats.titles = sorted(overall).map { row in
            var row = row
            row.episodes = episodeKeys[row.id]?.count ?? 0
            row.finished = Set((finishedByItem[row.id] ?? []).map(\.mediaKey)).count
            return row
        }
        stats.columns = columns
        stats.activeDays = days.count
        stats.finishedMovies = Set(finishes.filter { !$0.isEpisode }.map(\.mediaKey)).count
        stats.finishedEpisodes = Set(finishes.filter(\.isEpisode).map(\.mediaKey)).count
        return stats
    }

    static func duration(_ seconds: Double) -> String {
        let minutes = Int((seconds / 60).rounded(.down))
        if seconds > 0, minutes == 0 { return "under 1m" }
        if minutes < 60 { return "\(minutes)m" }
        return minutes % 60 == 0 ? "\(minutes / 60)h" : "\(minutes / 60)h \(minutes % 60)m"
    }
}

/// A complete month or year may include many thousands of viewing slices.
/// Keep the input snapshot off the SwiftUI view graph and compute it once.
struct ViewingReportRequest: Equatable, Sendable {
    let profile: UUID?
    let revision: UInt64
    let period: StatsPeriod
    let day: Date

    func project(_ document: ViewingDocument, calendar: Calendar) async -> ViewingStats? {
        guard !Task.isCancelled else { return nil }
        let calculation = Task.detached(priority: .userInitiated) { () -> ViewingStats? in
            guard !Task.isCancelled else { return nil }
            return ViewingStats.make(period: period, document: document, now: day, calendar: calendar)
        }
        let result = await withTaskCancellationHandler { await calculation.value } onCancel: { calculation.cancel() }
        return Task.isCancelled ? nil : result
    }
}

/// What is unfinished now, from the history. No time is claimed as watched.
struct UnfinishedTitle: Identifiable, Equatable {
    let entry: WatchHistoryEntry
    /// Estimated from the saved position; nil when the length is unknown.
    let minutesLeft: Int?
    var id: String { entry.id }

    static func list(_ entries: [WatchHistoryEntry]) -> [UnfinishedTitle] {
        entries.filter { $0.progress > 0 && !$0.isEffectivelyCompleted }.map { entry in
            let left = entry.durationSeconds > 0
                ? max(1, Int(((entry.durationSeconds - entry.positionSeconds) / 60).rounded(.up))) : nil
            return UnfinishedTitle(entry: entry, minutesLeft: left)
        }
    }
}
