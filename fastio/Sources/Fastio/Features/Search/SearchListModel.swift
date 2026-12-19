import Foundation

// MARK: - Search A list model
//
// Pure rules behind the list + inspector: which titles a scope shows, the
// chip counts, the fallback when a language has nothing, the row status line
// and the keyboard step. Kept free of views so the tests can pin them.

enum SearchListModel {
    /// Counts and keyboard order both come from the same deduplicated input.
    /// Filter on actual item type. Some mixed catalogues return TV entries
    /// alongside series, even under a movie section.
    static func counts(all: [MediaItem], people: Int, languages: [String: String]) -> SearchChipCounts {
        SearchChipCounts(
            all: all.count + people,
            movies: all.filter { $0.type == .movie }.count,
            series: all.filter { SearchFactsLogic.isSeries($0.type) }.count,
            people: people,
            languages: SearchFactsLogic.counts(all, languages: languages)
        )
    }

    /// Titles for a scope in the store’s display order.
    static func titles(_ display: [MediaItem], scope: SearchScope, languages: [String: String]) -> [MediaItem] {
        switch scope {
        case .all: return display
        case .type(let type):
            return display.filter { type == "series" ? SearchFactsLogic.isSeries($0.type) : $0.type.rawValue == type }
        case .people: return []
        case .language(let code): return display.filter { languages[SearchFactsLogic.key($0)] == code }
        }
    }

    struct Fallback: Equatable {
        /// Languages that do have matches, most first.
        var languages: [String]
        var items: [MediaItem]
    }

    /// When a language has no match: the titles in other known languages,
    /// grouped by language with the largest group first.
    static func fallback(_ display: [MediaItem], missing code: String, languages: [String: String]) -> Fallback {
        let others = display.filter { item in
            guard let language = languages[SearchFactsLogic.key(item)] else { return false }
            return language != code
        }
        let counts = SearchFactsLogic.counts(others, languages: languages)
        let order = counts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.map(\.key)
        let items = order.flatMap { language in others.filter { languages[SearchFactsLogic.key($0)] == language } }
        return Fallback(languages: order, items: items)
    }

    /// "No Telugu titles match “kaathuvaakula”. One match in Tamil:"
    static func fallbackMessage(query: String, missing code: String, fallback: Fallback) -> String {
        let missing = SearchFactsLogic.languageName(code)
        let head = "No \(missing) titles match “\(query)”."
        guard let first = fallback.languages.first else { return head }
        let count = fallback.items.count
        let amount = count == 1 ? "One match" : "\(count) matches"
        let place = fallback.languages.count == 1
            ? SearchFactsLogic.languageName(first)
            : fallback.languages.prefix(2).map(SearchFactsLogic.languageName).joined(separator: " and ")
                + (fallback.languages.count > 2 ? " and others" : "")
        return "\(head) \(amount) in \(place):"
    }

    /// Next index for ↑/↓. Nil means "leave the list upwards" (back to the field).
    static func step(from index: Int?, by delta: Int, count: Int) -> Int? {
        guard count > 0 else { return nil }
        guard let index else { return delta >= 0 ? 0 : nil }
        let next = index + delta
        if next < 0 { return nil }
        return min(next, count - 1)
    }

    /// Next chip for ⇥ (wraps).
    static func nextScope(_ scope: SearchScope, in order: [SearchScope], forward: Bool) -> SearchScope {
        guard !order.isEmpty else { return scope }
        let index = order.firstIndex(of: scope) ?? 0
        let next = (index + (forward ? 1 : -1) + order.count) % order.count
        return order[next]
    }

    struct RowStatus: Equatable {
        /// "1h 35m left", "E6 · 52m", "Watched"
        var text: String?
        var fraction: Double?
        var watched = false
    }

    static func percent(_ fraction: Double?) -> String? {
        guard let fraction, fraction.isFinite else { return nil }
        return "\(Int((min(1, max(0, fraction)) * 100).rounded()))%"
    }

    /// The trailing fact on a row. In-progress beats watched.
    static func status(for item: MediaItem, progress: PlayProgress, watched: Bool) -> RowStatus {
        let isSeries = SearchFactsLogic.isSeries(item.type)
        if progress.hasStarted {
            if isSeries {
                let episode = progress.episode.map { "E\($0)" }
                let left = progress.minutesLeft.map(formatMinutes)
                return RowStatus(text: joined([episode, left]) ?? percent(progress.fraction), fraction: progress.fraction)
            }
            return RowStatus(text: durationLeft(progress.minutesLeft) ?? percent(progress.fraction), fraction: progress.fraction)
        }
        if isSeries, progress.lastEpisodeFinished, let season = progress.nextSeason, let episode = progress.nextEpisode {
            return RowStatus(text: "S\(season) E\(episode) next")
        }
        return watched ? RowStatus(text: "Watched", watched: true) : RowStatus()
    }

    /// "Movie · 2024 · English", "Series · 2024 · 1 season".
    static func meta(for item: MediaItem, language: String?, seasons: Int? = nil) -> String {
        var parts = [item.type == .movie ? "Movie" : discoverTypeLabel(item.type.rawValue)]
        if let year = item.year { parts.append(String(year)) }
        if SearchFactsLogic.isSeries(item.type), let seasons, seasons > 0 {
            parts.append(seasons == 1 ? "1 season" : "\(seasons) seasons")
        } else if let language {
            parts.append(SearchFactsLogic.languageName(language))
        }
        return parts.joined(separator: " · ")
    }
}

struct SearchHit: Identifiable, Equatable {
    let item: MediaItem
    var person: SearchPerson?

    var id: String { person?.id ?? SearchFactsLogic.key(item) }
}

/// Authoritative order for the rows, keyboard, inspector and both Return keys.
/// A nil explicit selection follows the best match as a better result arrives.
/// Once the viewer chooses a row, preserve its identity when ranks change.
struct SearchProjection {
    let counts: SearchChipCounts
    let hits: [SearchHit]
    let people: [SearchHit]
    let titles: [SearchHit]
    let topHit: SearchHit?
    let fallbackMessage: String?

    init(items: [MediaItem], query: String, scope: SearchScope,
         facts: [String: SearchTitleFacts], known: [MediaItem] = [], loading: Bool = false) {
        let codes = facts.compactMapValues(\.languageCode)
        let credits = Self.credits(items: items, known: known, query: query, facts: facts)
        counts = SearchListModel.counts(all: items, people: credits.count, languages: codes)
        people = scope == .all || scope == .people ? credits : []
        var displayed = SearchListModel.titles(items, scope: scope, languages: codes)
        if case .language(let code) = scope, displayed.isEmpty, !loading, !items.isEmpty, !query.isEmpty {
            let alternate = SearchListModel.fallback(items, missing: code, languages: codes)
            displayed = alternate.items
            fallbackMessage = alternate.items.isEmpty ? nil :
                SearchListModel.fallbackMessage(query: query, missing: code, fallback: alternate)
        } else {
            fallbackMessage = nil
        }
        var rows = displayed.map { SearchHit(item: $0) }
        let showTopHit = !rows.isEmpty && (rows.count > 1 || !people.isEmpty)
        topHit = !query.isEmpty && fallbackMessage == nil && showTopHit ? rows.removeFirst() : nil
        titles = rows
        hits = (topHit.map { [$0] } ?? []) + people + titles
    }

    func selection(_ id: String?) -> SearchHit? {
        id.flatMap { key in hits.first { $0.id == key } } ?? hits.first
    }

    private static func credits(items: [MediaItem], known: [MediaItem], query: String,
                                facts: [String: SearchTitleFacts]) -> [SearchHit] {
        guard !query.isEmpty else { return [] }
        var seen = Set<String>(), result: [SearchHit] = []
        let wanted = TitleMatcher.Query(query)
        for item in items + known {
            guard let facts = facts[SearchFactsLogic.key(item)] else { continue }
            for person in facts.people {
                let name = TitleMatcher.fold(person.name)
                guard TitleMatcher.score(wanted, key: name, start: TitleMatcher.start(of: name)) != nil,
                      seen.insert(person.id).inserted else { continue }
                result.append(SearchHit(item: item, person: person))
            }
        }
        if let first = items.first {
            for person in (facts[SearchFactsLogic.key(first)]?.people ?? []).prefix(4)
                where seen.insert(person.id).inserted {
                result.append(SearchHit(item: first, person: person))
            }
        }
        return result
    }

    /// Recently played titles respect the search history switch and remain
    /// local to the active profile. Prefer a saved or registered item's art.
    static func recent(entries: [WatchHistoryEntry], saved: [MediaItem], enabled: Bool, limit: Int = 8) -> [MediaItem] {
        guard enabled, limit > 0 else { return [] }
        let byID = Dictionary(saved.map { (SearchFactsLogic.key($0), $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>(), result: [MediaItem] = []
        for entry in entries.sorted(by: { $0.updatedAt > $1.updatedAt }) {
            let key = SearchFactsLogic.key(entry.mediaItem)
            guard seen.insert(key).inserted else { continue }
            var item = byID[key] ?? entry.mediaItem
            item.background = item.background ?? entry.background ?? entry.still
            item.poster = item.poster ?? entry.poster
            result.append(item)
            if result.count >= limit { break }
        }
        return result
    }
}
