import FastioRecs
import Foundation

/// All state belongs to one visit by one unlocked profile. No history or
/// control identifiers leave the existing recommendation database.
enum TasteMode: Hashable, Sendable {
    case overview, wrapped
}

enum TasteTarget: Hashable, Sendable {
    case group(String)
    case person(Int)
}

struct TasteEntry: Identifiable, Sendable, Equatable {
    let id: TasteTarget
    let name: String
    let detail: String
}

struct TasteInterval: Sendable {
    let label: String
    let start: Date
    let end: Date
    let watches: Int
    let current: Bool
    let series: Bool
    let examples: [String]

    var unit: String { series ? (watches == 1 ? "episode" : "episodes") : (watches == 1 ? "film" : "films") }
    var days: Int {
        let calendar = Calendar.current
        let startDay = calendar.startOfDay(for: start)
        let endDay = calendar.startOfDay(for: end)
        return max(1, (calendar.dateComponents([.day], from: startDay, to: endDay).day ?? 0) + 1)
    }

    var range: String {
        let style = Date.IntervalFormatStyle().day().month(.abbreviated).year()
        return (start..<end).formatted(style)
    }

    var months: String {
        let style = Date.FormatStyle().month(.abbreviated)
        let first = start.formatted(style)
        let last = end.formatted(style)
        return Calendar.current.isDate(start, equalTo: end, toGranularity: .month) ? first : "\(first)–\(last)"
    }
}

struct TasteYear: Sendable {
    let year: Int
    let through: Date
    let minutes: Int
    let titles: Int
    let episodes: Int
    let languages: [String]
    let people: [TasteEntry]
    let eras: [TasteInterval]

    var isEmpty: Bool {
        minutes == 0 && titles == 0 && episodes == 0 && languages.isEmpty && people.isEmpty && eras.isEmpty
    }
}

struct TasteReport: Sendable {
    typealias Action = TasteControls.Action

    let groups: [TasteEntry]
    let people: [TasteEntry]
    let eras: [TasteInterval]
    let years: [Int]
    let latest: TasteYear
    let choices: [TasteTarget: Action]
    let yearData: @Sendable (Int) async throws -> TasteYear
    let save: @Sendable (TasteTarget, Action) async throws -> Void

    var isEmpty: Bool {
        groups.isEmpty && people.isEmpty && eras.isEmpty && latest.isEmpty && years.count <= 1
    }

    enum Problem: Error { case notReady, wrongProfile }

    /// Run SQLite initialisation, projection and label resolution off the UI actor.
    @concurrent static func load(url: URL, profile: UUID, now: Date = .now,
                                 ledger: ViewingDocument? = nil) async throws -> Self {
        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: url.path) else { throw Problem.notReady }
        let store = try RecsStore(at: url)
        let key = profile.uuidString.lowercased()
        let snapshot = try await store.tasteSnapshot(profile: key)
        try Task.checkCancellation()
        guard snapshot.events.allSatisfy({ $0.profile == key }) else { throw Problem.wrongProfile }
        let tuning = try await store.configuration(profile: key) ?? Tuning()
        try Task.checkCancellation()
        let calendar = Calendar(identifier: .gregorian)
        let current = calendar.component(.year, from: now)
        let recorded = snapshot.events.lazy.filter {
            $0.date <= now && [.finish, .rewatch, .watchTime, .like, .rating, .moreLikeThis].contains($0.signal)
        }
        // Some worker imports have finish events without time slices. Use the
        // active profile's existing ledger to fill only missing year totals.
        let measured = measuredMinutes(ledger, through: now)
        let years = Set(recorded.map { calendar.component(.year, from: $0.date) })
            .union(measured.keys).union([current]).sorted()
        let page = await Recommender().tastePage(snapshot, now: now, year: current, tuning: tuning)
        try Task.checkCancellation()
        let controls = page.controls
        var choices = [TasteTarget: Action]()
        for id in controls.pinnedPeople { choices[.person(id)] = .pin }
        for id in controls.mutedPeople { choices[.person(id)] = .mute }
        for label in controls.pinnedGroups { choices[.group(label)] = .pin }
        for label in controls.mutedGroups { choices[.group(label)] = .mute }

        var groups = [TasteEntry]()
        var labels = Set<String>()
        for group in page.groups where !group.name.isEmpty && labels.insert(group.name).inserted {
            let names = group.examples.compactMap { snapshot.titles[$0]?.name }.prefix(3)
            groups.append(TasteEntry(id: .group(group.name), name: group.name, detail: names.joined(separator: " · ")))
        }
        // Muting removes a group from learned clusters. Its control must still
        // be reachable, including after restarting the app.
        for label in controls.pinnedGroups.union(controls.mutedGroups).subtracting(labels).sorted() {
            groups.append(TasteEntry(id: .group(label), name: label, detail: ""))
        }
        var people = entries(page.people)
        let known = Set(people.map(\.id))
        let missing = controls.pinnedPeople.union(controls.mutedPeople).filter { !known.contains(.person($0)) }
        if !missing.isEmpty {
            var lookup = [Int: Credit]()
            for title in snapshot.titles.values {
                for credit in title.credits where credit.role != .banner && missing.contains(credit.id) {
                    lookup[credit.id] = credit
                }
            }
            for id in missing.sorted() {
                people.append(lookup[id].map(person) ?? TasteEntry(id: .person(id), name: "Person \(id)", detail: ""))
            }
        }

        return Self(groups: groups, people: people, eras: intervals(page.eras, snapshot),
                    years: years, latest: annual(page.wrapped, snapshot, now, measured), choices: choices,
                    yearData: { year in
                        try Task.checkCancellation()
                        let result = await Recommender().tastePage(snapshot, now: now, year: year, tuning: tuning)
                        try Task.checkCancellation()
                        return annual(result.wrapped, snapshot, now, measured)
                    }, save: { target, action in
                        try Task.checkCancellation()
                        switch target {
                        case .group(let name): try await store.updateTaste(profile: key, group: name, action: action)
                        case .person(let id): try await store.updateTaste(profile: key, person: id, action: action)
                        }
                    })
    }

    private static func entries(_ people: [TastePageData.Person]) -> [TasteEntry] {
        var seen = Set<Int>()
        return people.compactMap { value in
            let credit = value.credit
            guard credit.role != .banner, value.affinity > 0, seen.insert(credit.id).inserted else { return nil }
            return person(credit)
        }
    }

    private static func person(_ credit: Credit) -> TasteEntry {
        let role = credit.role == .cast ? "Actor" : credit.role.rawValue.capitalized
        return TasteEntry(id: .person(credit.id), name: credit.name, detail: role)
    }

    private static func intervals(_ eras: [TasteEra], _ snapshot: FastioRecs.Snapshot) -> [TasteInterval] {
        eras.reversed().map { item in
            let series = item.examples.first?.kind == .tv
            let names = series ? [] : Array(item.examples.compactMap { snapshot.titles[$0]?.name }.prefix(3))
            return TasteInterval(label: item.label, start: item.start, end: item.end, watches: item.watches,
                                 current: item.current, series: series, examples: names)
        }
    }

    private static func measuredMinutes(_ document: ViewingDocument?, through now: Date) -> [Int: Int] {
        guard let document else { return [:] }
        let today = ViewingStats.dayKey(Calendar.current.dateComponents([.year, .month, .day], from: now))
        var seconds = [Int: Double]()
        for slice in document.slices where slice.seconds.isFinite && slice.seconds > 0 && slice.day <= today {
            guard slice.day.count == 10, let year = Int(slice.day.prefix(4)), year > 0 else { continue }
            seconds[year, default: 0] += slice.seconds
        }
        return seconds.compactMapValues { Int(exactly: ($0 / 60).rounded(.down)) }
    }

    private static func annual(_ value: TastePageData.Wrapped, _ snapshot: FastioRecs.Snapshot,
                               _ now: Date, _ measured: [Int: Int]) -> TasteYear {
        let calendar = Calendar(identifier: .gregorian)
        let end = calendar.date(from: DateComponents(year: value.year, month: 12, day: 31, hour: 23, minute: 59)) ?? now
        let languages = value.topLanguages.map { Locale.current.localizedString(forLanguageCode: $0) ?? $0 }
        let minutes = value.recordedMinutes > 0 ? value.recordedMinutes : measured[value.year] ?? 0
        return TasteYear(year: value.year, through: min(now, end), minutes: minutes,
                         titles: value.finishedTitles, episodes: value.completedEpisodes, languages: languages,
                         people: entries(value.topPeople), eras: intervals(value.eras, snapshot))
    }
}
