import Foundation

public struct TasteControls: Codable, Sendable {
    public var pinnedPeople: Set<Int> = []
    public var mutedPeople: Set<Int> = []
    public var pinnedGroups: Set<String> = []
    public var mutedGroups: Set<String> = []

    public init() {}

    public enum Action: String, Codable, Sendable { case pin, mute, clear }
    public mutating func set(person: Int, _ action: Action) {
        pinnedPeople.remove(person)
        mutedPeople.remove(person)
        if action == .pin { pinnedPeople.insert(person) }
        if action == .mute { mutedPeople.insert(person) }
    }

    public mutating func set(group: String, _ action: Action) {
        pinnedGroups.remove(group)
        mutedGroups.remove(group)
        if action == .pin { pinnedGroups.insert(group) }
        if action == .mute { mutedGroups.insert(group) }
    }

    /// A muted cluster is removed from the learned samples. A title can
    /// then acquire a different nearest neighbour, so also check its own
    /// group and the label used by the viewing timeline.
    func mutes(_ title: Title) -> Bool {
        if !mutedPeople.isEmpty, title.credits.contains(where: {
            $0.role != .banner && mutedPeople.contains($0.id)
        }) { return true }
        guard !mutedGroups.isEmpty else { return false }
        if mutedGroups.contains(title.tasteGroup) { return true }
        if title.id.kind == .tv { return mutedGroups.contains(title.name) }
        return title.anime && mutedGroups.contains("\(languageName(title.language)) \(title.genre)")
    }
}

extension Title {
    var tasteGroup: String {
        let label = anime ? "Anime \(slotGenre)" : "\(languageName(language)) \(slotGenre)"
        return label.trimmingCharacters(in: .whitespaces)
    }
}

extension Event {
    static func recordedZone(_ offset: Int?) -> TimeZone? {
        guard let offset, (-840...840).contains(offset) else { return nil }
        return TimeZone(secondsFromGMT: offset * 60)
    }

    /// Some imports omit season one. Use the same identity for the same
    /// regular episode across binge detection, the timeline and Wrapped.
    var regularEpisodeKey: String? {
        guard title.kind == .tv, let episode, episode > 0, (season ?? 1) > 0 else { return nil }
        return "\(title):\(season ?? 1):\(episode)"
    }
}

public struct RewatchCycle: Codable, Sendable {
    public var title: TitleID
    public var name: String
    public var watches: [Date]
    public var intervalDays: Double
    public var next: Date
    public var confidence: Double
}

public struct TasteEra: Codable, Sendable {
    public var label: String
    public var start: Date
    public var end: Date
    public var watches: Int
    public var current: Bool
    public var examples: [TitleID]
}

public struct TastePageData: Codable, Sendable {
    public struct Group: Codable, Sendable {
        public let name: String
        public let strength: Double
        public let examples: [TitleID]
    }
    public struct Person: Codable, Sendable {
        public let credit: Credit
        public let affinity: Double
    }
    public struct Wrapped: Codable, Sendable {
        public let year: Int
        public let finishedTitles: Int
        public let completedEpisodes: Int
        public let recordedMinutes: Int
        public let topLanguages: [String]
        public let topPeople: [Person]
        public let eras: [TasteEra]
    }
    public let groups: [Group]
    public let people: [Person]
    public let eras: [TasteEra]
    public let repeatWatches: [RewatchCycle]
    public let controls: TasteControls
    public let wrapped: Wrapped
}

struct Behavior {
    let rewatch: [TitleID: RewatchCycle]
    let era: [TasteEra]
    let boredom: [SegmentKind: Double]
    let bedtime: Int?
    let viewingWindow: Double?
    let surprises: [String: Double]
    let qualityDislikes: [String: Double]

    init(snapshot: Snapshot, events: [Event], now: Date) {
        boredom = PlaybackLearning.boredomMap(events)
        let bedtime = PlaybackLearning.bedtime(events)
        self.bedtime = bedtime
        let allSessions = PlaybackLearning.sessions(events)
        let viewerHour = Calendar.current.component(.hour, from: now)
        let similarOccasion = allSessions.compactMap { session -> Double? in
            guard let start = session.first(where: { $0.signal == .start }),
                  let end = session.last(where: { $0.signal == .sessionEnd }),
                  Taste.weekend(start.date, offset: start.timezoneOffsetMinutes) == Taste.weekend(now),
                  min(abs(PlaybackLearning.localMinute(start) / 60 - viewerHour),
                      24 - abs(PlaybackLearning.localMinute(start) / 60 - viewerHour)) <= 3 else { return nil }
            let minutes = end.date.timeIntervalSince(start.date) / 60
            return (5...360).contains(minutes) ? minutes : nil
        }.sorted()
        let inferred = similarOccasion.count >= 3 ? similarOccasion[similarOccasion.count / 2] : nil
        if let bedtime {
            let clock = Calendar.current.dateComponents([.hour, .minute], from: now)
            let minute = (clock.hour ?? 0) * 60 + (clock.minute ?? 0)
            let remaining = (bedtime - minute + 1_440) % 1_440
            if remaining <= 180 { viewingWindow = max(5, min(Double(remaining), inferred ?? 180)) }
            else if remaining >= 1_380 { viewingWindow = min(25, inferred ?? 25) }
            else { viewingWindow = inferred }
        } else {
            viewingWindow = inferred
        }
        var cycles = [TitleID: RewatchCycle]()
        let watched = events.filter {
            guard $0.signal == .finish || $0.signal == .rewatch,
                  let title = snapshot.titles[$0.title] else { return false }
            return !snapshot.controls.mutes(title)
        }
        for (id, history) in Dictionary(grouping: watched, by: \.title) where id.kind == .movie {
            guard let title = snapshot.titles[id] else { continue }
            var distinct = [Date]()
            for event in history.sorted(by: { $0.date < $1.date }) {
                if let earlier = distinct.last, days(event.date, since: earlier) < 7 { continue }
                distinct.append(event.date)
            }
            guard distinct.count >= 2, let latest = distinct.last else { continue }
            let intervals = zip(distinct.dropFirst(), distinct).map { days($0, since: $1) }.sorted()
            let interval = intervals[intervals.count / 2]
            guard (25...1_095).contains(interval) else { continue }
            let consistency = mean(intervals.map { abs($0 - interval) / interval })
            let confidence = bounded((0.43 + Double(intervals.count - 1) * 0.17) / (1 + consistency))
            cycles[id] = RewatchCycle(title: id, name: title.name, watches: distinct, intervalDays: interval,
                                      next: latest.addingTimeInterval(interval * 86_400), confidence: confidence)
        }
        rewatch = cycles
        era = Self.eras(watches: watched, titles: snapshot.titles, now: now)

        var records = [String: (total: Double, count: Int)]()
        for event in events where event.signal == .rating {
            guard let title = snapshot.titles[event.title] else { continue }
            let expected = event.expectedRating ?? (title.votes >= 25 ? title.quality / 2 : 3.25)
            let surprise = event.value - expected
            for key in Self.attributes(title) {
                records[key, default: (0, 0)].total += surprise
                records[key, default: (0, 0)].count += 1
            }
        }
        surprises = records.mapValues { $0.total / Double($0.count + 4) }
        var skips = [String: Double]()
        for event in events where event.signal == .abandon || event.signal == .notInterested {
            guard let title = snapshot.titles[event.title] else { continue }
            for tag in title.keywords { skips[tag, default: 0] += event.signal == .notInterested ? 1 : 0.5 }
        }
        qualityDislikes = skips
    }

    func surprise(for title: Title) -> Double {
        let keys = Self.attributes(title)
        let evidence = keys.map { key in
            surprises[key, default: 0] * (key.hasPrefix("language:") ? 0.35 : 1)
        }.sorted(by: >).prefix(4)
        let affinity = evidence.reduce(0, +) / 4
        return max(0, affinity) / (1 + log1p(max(0, title.popularity)) / 3)
    }

    func fit(_ title: Title) -> Double {
        let predicted = title.segmentMix ?? [
            .song: title.genres.contains("Music") || title.keywords.contains(where: { $0.lowercased().contains("musical") }) ? 0.60 : 0,
            .action: title.genres.contains("Action") || title.genres.contains("Action & Adventure") ? 0.45 : 0,
            .dialogue: title.genres.contains("Drama") || title.genres.contains("Romance") ? 0.45 : 0
        ]
        let reward = SegmentKind.allCases.reduce(0.0) {
            $0 + bounded(predicted[$1, default: 0]) * boredom[$1, default: 0]
        }
        let badTags = title.keywords.map { qualityDislikes[$0, default: 0] }.max() ?? 0
        var time = 0.0
        if let window = viewingWindow, let runtime = title.runtime {
            let difference = Double(runtime) - window
            time = difference <= 0 ? 0.16 : -min(0.4, difference / 220)
        }
        return reward * 0.26 + time - bounded(badTags * 0.035, 0.20)
    }

    func due(_ title: TitleID, now: Date) -> Double {
        guard let cycle = rewatch[title] else { return 0 }
        let delta = days(now, since: cycle.next)
        guard delta >= -40, delta <= 100 else { return 0 }
        return cycle.confidence * exp(-abs(delta) / 40)
    }

    private static func attributes(_ title: Title) -> [String] {
        ["language:" + title.language] + title.genres.map { "genre:" + $0.lowercased() }
            + title.keywords.prefix(20).map { "keyword:" + $0.lowercased() }
    }

    private static func eras(watches: [Event], titles: [TitleID: Title], now: Date) -> [TasteEra] {
        enum Phase: Hashable {
            case series(TitleID)
            case films(language: String, genre: String, anime: Bool)
        }
        var cal = Calendar(identifier: .gregorian)
        var phases = [Phase: [Int: [String: Event]]]()
        for event in watches where event.date <= now {
            guard let title = titles[event.title] else { continue }
            cal.timeZone = Event.recordedZone(event.timezoneOffsetMinutes) ?? .gmt
            let month = cal.dateComponents([.year, .month], from: event.date)
            guard let year = month.year, let number = month.month else { continue }
            let bucket = year * 12 + number
            let phase: Phase
            let key: String
            if title.id.kind == .tv {
                guard let episode = event.regularEpisodeKey else { continue }
                phase = .series(title.id)
                key = episode
            } else {
                guard !title.language.isEmpty, !title.genre.isEmpty else { continue }
                phase = .films(language: title.language, genre: title.genre, anime: title.anime)
                key = title.id.description
            }
            // History imports and the player may both report the same finish.
            if let previous = phases[phase]?[bucket]?[key], previous.date >= event.date { continue }
            phases[phase, default: [:]][bucket, default: [:]][key] = event
        }
        return phases.flatMap { phase, windows -> [TasteEra] in
            let label: String
            switch phase {
            case .series(let id): label = titles[id]?.name ?? ""
            case .films(let language, let genre, _): label = "\(languageName(language)) \(genre)"
            }
            guard !label.isEmpty else { return [] }
            let active = windows.filter { $0.value.count >= 4 }.sorted { $0.key < $1.key }
            var merged = [[Event]]()
            var previous: Int?
            for (month, records) in active {
                let events = Array(records.values)
                if let previous, month == previous + 1, !merged.isEmpty { merged[merged.count - 1] += events }
                else { merged.append(events) }
                previous = month
            }
            return merged.compactMap { events in
                let ordered = events.sorted {
                    $0.date == $1.date ? $0.title < $1.title : $0.date > $1.date
                }
                guard let start = ordered.last?.date, let end = ordered.first?.date else { return nil }
                // In long phases retain the most recent independent examples.
                var seen = Set<TitleID>()
                let examples = ordered.compactMap { seen.insert($0.title).inserted ? $0.title : nil }
                return TasteEra(label: label, start: start, end: end, watches: events.count,
                                current: days(now, since: end) <= 45, examples: Array(examples.prefix(8)))
            }
        }.sorted { a, b in
            if a.end != b.end { return a.end > b.end }
            if a.label != b.label { return a.label < b.label }
            return a.examples.lexicographicallyPrecedes(b.examples)
        }
    }
}

extension Recommender {
    @concurrent public func tastePage(_ snapshot: Snapshot, now: Date = .now, year: Int? = nil,
                                      tuning: Tuning = Tuning()) async -> TastePageData {
        let taste = Taste(snapshot, now: now, tuning: tuning)
        let cal = Calendar(identifier: .gregorian)
        let year = year ?? cal.component(.year, from: now)
        let yearEvents = taste.grouped.values.flatMap { $0 }.filter { event in
            var local = cal
            if let zone = Event.recordedZone(event.timezoneOffsetMinutes) { local.timeZone = zone }
            else if event.source == .letterboxd { local.timeZone = .gmt }
            return local.component(.year, from: event.date) == year
        }.sorted { ($0.date, $0.key) < ($1.date, $1.key) }
        // Muting changes highlights, never the viewer's historical totals.
        let highlights = yearEvents.filter { event in
            guard let title = snapshot.titles[event.title] else { return false }
            return !snapshot.controls.mutes(title)
        }
        let annual = Taste(Snapshot(titles: snapshot.titles, events: highlights, controls: snapshot.controls), now: now, tuning: tuning)
        func people(_ taste: Taste, annual: Bool = false) -> [TastePageData.Person] {
            var seen = Set<Int>()
            let raw = taste.people.compactMap { credit, affinity -> TastePageData.Person? in
                guard credit.role != .banner, !taste.controls.mutedPeople.contains(credit.id),
                      !annual || affinity > 0 else { return nil }
                return TastePageData.Person(credit: credit, affinity: affinity)
            }.sorted {
                let a = $0.credit, b = $1.credit
                let pinned = taste.controls.pinnedPeople
                if ($0.affinity > 0) != ($1.affinity > 0) { return $0.affinity > 0 }
                if pinned.contains(a.id) != pinned.contains(b.id) { return pinned.contains(a.id) }
                if $0.affinity != $1.affinity { return $0.affinity > $1.affinity }
                return (a.id, a.role.rawValue, a.billing, a.name) < (b.id, b.role.rawValue, b.billing, b.name)
            }
            return Array(raw.filter { seen.insert($0.credit.id).inserted }.prefix(annual ? 10 : 35))
        }
        let watches = yearEvents.filter { [.finish, .rewatch].contains($0.signal) }
        let episodeIDs = Set(watches.compactMap(\.regularEpisodeKey))
        let seconds = yearEvents.reduce(0.0) { sum, event in
            guard event.signal == .watchTime, event.value.isFinite, event.value > 0,
                  Int(exactly: ((sum + event.value) / 60).rounded(.down)) != nil else { return sum }
            return sum + event.value
        }
        let wrapped = TastePageData.Wrapped(year: year, finishedTitles: Set(watches.map(\.title)).count,
            completedEpisodes: episodeIDs.count,
            recordedMinutes: Int(seconds / 60),
            topLanguages: annual.languages.sorted { ($0.value, $0.key) > ($1.value, $1.key) }.prefix(5).map(\.key),
            topPeople: people(annual, annual: true), eras: annual.behavior.era)
        let groups = taste.clusters.sorted {
            let pinned = taste.controls.pinnedGroups
            if pinned.contains($0.label) != pinned.contains($1.label) { return pinned.contains($0.label) }
            if $0.mass != $1.mass { return $0.mass > $1.mass }
            return $0.representative.id < $1.representative.id
        }
        return TastePageData(groups: groups.map {
            TastePageData.Group(name: $0.label, strength: $0.mass, examples: $0.samples.map { $0.title.id })
        }, people: people(taste), eras: taste.behavior.era,
                           repeatWatches: taste.behavior.rewatch.values.sorted { ($0.next, $0.title) < ($1.next, $1.title) },
                           controls: snapshot.controls, wrapped: wrapped)
    }
}
