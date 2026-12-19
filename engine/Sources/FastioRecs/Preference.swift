import Accelerate
import Foundation

public struct Tuning: Codable, Equatable, Sendable {
    public var halfLifeDays: Double
    public var shrinkage: Double
    public var exploration: Double
    public var popularityWeight: Double = 0
    public var languageStrength: Double = 1.35
    public var roleScales: [Role: Double] = [:]
    public var eventCap: Int = 2
    public var comfortCap: Int = 6
    public var diversityDecay: Double = 0.30
    public var noveltyPenalty: Double = 0.55
    public var threadStrength: Double = 1.0
    public var negativeAffinity: Double = 1.5

    public init(halfLifeDays: Double = 365, shrinkage: Double = 3, exploration: Double = 0.1) {
        self.halfLifeDays = max(1, halfLifeDays)
        self.shrinkage = max(1, shrinkage)
        self.exploration = bounded(exploration, 0.2)
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // Saved configurations with missing fields keep their original defaults.
        self.init(halfLifeDays: try values.decodeIfPresent(Double.self, forKey: .halfLifeDays) ?? 548,
                  shrinkage: try values.decodeIfPresent(Double.self, forKey: .shrinkage) ?? 3,
                  exploration: try values.decodeIfPresent(Double.self, forKey: .exploration) ?? 0.1)
        popularityWeight = try values.decodeIfPresent(Double.self, forKey: .popularityWeight) ?? popularityWeight
        languageStrength = try values.decodeIfPresent(Double.self, forKey: .languageStrength) ?? 0.95
        roleScales = try values.decodeIfPresent([Role: Double].self, forKey: .roleScales) ?? roleScales
        eventCap = try values.decodeIfPresent(Int.self, forKey: .eventCap) ?? eventCap
        comfortCap = try values.decodeIfPresent(Int.self, forKey: .comfortCap) ?? comfortCap
        diversityDecay = try values.decodeIfPresent(Double.self, forKey: .diversityDecay) ?? diversityDecay
        noveltyPenalty = try values.decodeIfPresent(Double.self, forKey: .noveltyPenalty) ?? noveltyPenalty
        threadStrength = try values.decodeIfPresent(Double.self, forKey: .threadStrength) ?? 1.25
        negativeAffinity = try values.decodeIfPresent(Double.self, forKey: .negativeAffinity) ?? 1
    }

}

struct Taste {
    struct Item {
        let title: Title
        let score: Double
        let comfort: Double
        let event: Double
        let finished: Bool
        let started: Bool
        let known: Bool
        let watched: Bool
        let premium: Bool
        let cached: Bool
        let core: Bool
        let resting: Bool
        let rejected: Bool
        let shown: Int
        let last: Date
        let activity: Date?
        let fraction: Double
        let season: Int?
        let sessionInterest: Double
        let theatre: Bool
        let snoozed: Bool
        let eventOnly: Bool
        let premiumArrival: Date?
        let cacheArrival: Date?
    }

    struct Cluster {
        var label: String
        var samples: [Item]
        var mass: Double
        var representative: Title { samples[0].title }
        func matchesSlot(_ title: Title) -> Bool {
            title.language == representative.language &&
                (representative.slotGenre.isEmpty || title.genres.contains(representative.slotGenre)) &&
                (!representative.anime || title.anime)
        }
    }

    let items: [TitleID: Item]
    let grouped: [TitleID: [Event]]
    let clusters: [Cluster]
    let people: [Credit: Double]
    let affinity: [String: Double]
    let genreTaste: [String: Double]
    let languages: [String: Double]
    let industries: [String: Double]
    let positiveCredits: [String: Int]
    let roleWeights: [Role: Double]
    let eventAffinity: [String: Double]
    let ratingMean: Double
    let highRating: Double
    let lowRating: Double
    let lastFinished: Title?
    let contextualTV: Double
    let sampleCount: Int
    let behavior: Behavior
    let controls: TasteControls

    init(_ snapshot: Snapshot, now: Date, tuning: Tuning) {
        let recorded = snapshot.events.filter { $0.date <= now }
        let visible = PlaybackLearning.effective(recorded, usualBedtime: PlaybackLearning.bedtime(recorded)).sorted {
            $0.date == $1.date ? $0.key < $1.key : $0.date < $1.date
        }
        grouped = Dictionary(grouping: visible, by: \.title)
        behavior = Behavior(snapshot: snapshot, events: visible, now: now)
        controls = snapshot.controls
        let ratingValues = grouped.values.compactMap { $0.last { $0.signal == .rating }?.value }.sorted()
        let ratingMean = ratingValues.isEmpty ? 3.5 : mean(ratingValues)
        let highRating = ratingValues.isEmpty ? 4 : ratingValues[Int(Double(ratingValues.count - 1) * 0.75)]
        self.ratingMean = ratingMean
        self.highRating = highRating
        lowRating = ratingValues.isEmpty ? 2.5 : ratingValues[Int(Double(ratingValues.count - 1) * 0.25)]
        var items = [TitleID: Item]()
        for (id, events) in grouped {
            guard let title = snapshot.titles[id], let last = events.last else { continue }
            let rating = events.last { $0.signal == .rating }?.value
            let watches = events.filter { [.start, .progress, .finish, .rewatch].contains($0.signal) }
            let attended = events.last { $0.signal == .alreadySeen }
            let locallyWatched = watches.contains { [.history, .stats, .supabase, .app].contains($0.source) }
            let finished = attended != nil || events.contains { $0.signal == .rating && $0.source != .app } || watches.contains { $0.signal == .finish || $0.signal == .rewatch || $0.value >= 0.9 && $0.signal == .progress }
            let watched = finished || !watches.isEmpty || events.contains {
                $0.source == .history || $0.source == .letterboxd && $0.signal == .rating
            }
            let intent = events.filter { $0.signal == .intent }
            let rewatch = events.contains { $0.signal == .rewatch }
            let watchedEpisodes = Dictionary(grouping: watches.filter {
                $0.episode != nil && ($0.signal == .finish || $0.signal == .progress && $0.value >= 0.6)
            }, by: { Int($0.date.timeIntervalSince1970 / 86_400) })
            let binge = watchedEpisodes.values.map {
                Set($0.map { "\($0.season ?? 0):\($0.episode ?? 0)" }).count
            }.max() ?? 0
            let releaseMoments = [title.release, title.theatricalIndia, title.digitalRelease].compactMap { $0 }
            let dayOne = watches.first.map { first in
                releaseMoments.contains { (0...3).contains(days(first.date, since: $0)) }
            } ?? false
            let hype = bounded((dayOne ? 0.85 : 0) + Double(intent.count) * 0.23, 1.6)
            let eventOnly = hype >= 0.6 && (rating.map { $0 < 3 } ?? (intent.count >= 2 && !finished && !rewatch))
            let abandon = events.last { $0.signal == .abandon }
            let confirmedAbandon = abandon.map { a in !watches.contains { $0.date > a.date && $0.value >= 0.2 } } ?? false
            let liked = events.last { [.like, .moreLikeThis].contains($0.signal) }.map { $0.value > 0 } ?? false
            let decision = events.last { [.notInterested, .moreLikeThis].contains($0.signal) }
            let excluded = decision?.signal == .notInterested && (decision?.value ?? 0) > 0
            let core = !eventOnly && (rating.map { $0 >= max(highRating, 4) } ?? false) && (liked || rewatch || rating == 5)
            let tasteDate = events.last { [.rating, .finish, .rewatch, .like, .abandon].contains($0.signal) }?.date ?? last.date
            let decay = core ? 1 : exp2(-max(0, days(now, since: tasteDate)) / tuning.halfLifeDays)
            let implicit = (finished && attended == nil ? 0.55 : 0) + (rewatch ? 0.95 : 0)
                + bounded(Double(max(0, binge - 1)) * 0.18, 0.7) + (dayOne && (finished || liked) ? 0.15 : 0)
                - (confirmedAbandon ? 1.5 : 0)
            let centered = rating.map { 1.45 * ($0 - ratingMean) } ?? 0
            let explicit = centered + (liked ? 0.6 : 0)
            // Intent and day-one curiosity are not evidence of satisfaction.
            let taste = eventOnly ? min(0, centered) : explicit + implicit * (rating == nil ? 1 : 0.38)
            let reset = events.last { [.start, .finish, .details, .notInterested, .moreLikeThis].contains($0.signal) }?.date ?? .distantPast
            let impressions = events.filter {
                $0.date > reset && ($0.signal == .ignored ||
                    $0.signal == .impression && ($0.visibleSeconds ?? 1) >= 0.5 && days(now, since: $0.date) >= 2)
            }
            var impressionKeys = Set<String>()
            var restUntil = Date.distantPast
            for impression in impressions {
                if impression.date < restUntil { continue }
                if impressionKeys.count >= 3 { impressionKeys.removeAll(keepingCapacity: true) }
                impressionKeys.insert(impression.impression ?? impression.key)
                if impressionKeys.count == 3 { restUntil = impression.date.addingTimeInterval(30 * 86_400) }
            }
            let resting = now < restUntil
            let shown = resting || impressionKeys.count < 3 ? impressionKeys.count : 0
            let latestProgress = watches.last { [.history, .supabase, .app, .trakt, .simkl].contains($0.source) }
            let theatre = !locallyWatched && watches.contains { watch in
                watch.source == .letterboxd && (title.theatricalIndia ?? title.release)
                    .map { (-3...18).contains(days(watch.date, since: $0)) } == true
            }
            let currentAvailability = events.last { [.availability, .intent].contains($0.signal) }
            let copyHistory = events.filter { ($0.signal == .availability || $0.signal == .intent) && $0.cached != nil }
            let lastUncached = copyHistory.last { $0.cached == false }?.date ?? .distantPast
            let cachedArrival = currentAvailability?.cached == true
                ? copyHistory.first { $0.date >= lastUncached && $0.cached == true }?.date : nil
            let lastMissing = copyHistory.last { $0.cached == false || $0.signal == .availability && $0.premium != true }?.date ?? .distantPast
            let arrived = currentAvailability?.cached == true
                ? copyHistory.first { $0.date >= lastMissing && $0.premium == true && $0.cached == true }?.date : nil
            let snoozed = events.last { $0.signal == .notNow }.map { days(now, since: $0.date) < 30 } ?? false
            let interest = events.filter { now.timeIntervalSince($0.date) <= 1_800 }.reduce(0.0) { value, event in
                switch event.signal {
                case .hover where event.value >= 1.5: value + 0.06
                case .details: value + (event.value < 5 ? -0.12 : 0.08)
                case .preview: value + 0.12 * bounded(event.value)
                case .search: value + 0.10
                default: value
                }
            }
            let fraction: Double
            switch latestProgress?.signal {
            case .finish, .rewatch: fraction = 1
            case .progress: fraction = latestProgress?.value ?? 0
            default: fraction = 0
            }
            items[id] = Item(title: title, score: (excluded ? min(taste, -2) : taste) * decay,
                             comfort: eventOnly || excluded ? 0 : bounded((rewatch ? 1.0 : 0) + Double(max(0, binge - 1)) * 0.24, 1.5) * decay,
                             event: hype, finished: finished, started: !watches.isEmpty,
                             known: watched || !intent.isEmpty || events.contains { [.search, .details, .rating, .like].contains($0.signal) },
                             watched: watched,
                             premium: currentAvailability?.signal == .availability ? currentAvailability?.premium == true : intent.contains { $0.premium == true },
                             cached: currentAvailability?.cached == true,
                             core: core, resting: resting, rejected: excluded, shown: shown,
                             last: last.date, activity: latestProgress?.date, fraction: fraction,
                             season: latestProgress?.season, sessionInterest: max(-0.3, min(0.3, interest)),
                             theatre: theatre, snoozed: snoozed, eventOnly: eventOnly, premiumArrival: arrived, cacheArrival: cachedArrival)
        }
        self.items = items
        sampleCount = items.values.filter { $0.started || $0.finished || abs($0.score) > 0.05 }.count

        var creditTotals = [Credit: (sum: Double, count: Double)]()
        var positiveCredits = [String: Int]()
        var industryTotals = [String: Double]()
        var genreTotals = [String: [Double]]()
        var languageTotals = [String: Double]()
        var eventTotals = [String: Double]()
        let sorted = items.values.sorted { $0.title.id < $1.title.id }
        for item in sorted {
            if abs(item.score) > 0.025 {
                for credit in item.title.credits {
                    let recentLike = grouped[item.title.id]?.contains {
                        $0.signal == .like && $0.value > 0 && (0...400).contains(days(now, since: $0.date))
                    } == true
                    let rating = grouped[item.title.id]?.last { $0.signal == .rating }?.value
                    let craft = [.composer, .cinematographer, .editor].contains(credit.role)
                    let craftLift = craft && recentLike && !item.eventOnly && (rating ?? 3.5) >= 3 ? 0.45 : 0
                    creditTotals[credit, default: (0, 0)].sum += (item.score + craftLift) * credit.weight
                    creditTotals[credit, default: (0, 0)].count += credit.weight
                }
                if grouped[item.title.id]?.last(where: { $0.signal == .rating })
                    .map({ $0.value >= 3.5 && $0.value > ratingMean - 0.25 }) == true && !item.eventOnly {
                    for key in Set(item.title.credits.map(\.affinityKey)) {
                        positiveCredits[key, default: 0] += 1
                    }
                }
                for genre in item.title.genres {
                    genreTotals["\(item.title.language):\(genre)", default: []].append(item.score)
                }
            }
            if !item.title.language.isEmpty && !item.eventOnly && (item.finished || item.score >= 0.65) {
                let weight = max(0, item.score) * 2.2 + (item.finished ? 0.24 : 0) + item.comfort * 0.75
                languageTotals[item.title.language, default: 0] += weight
                for country in item.title.origin {
                    industryTotals["\(item.title.language):\(country)", default: 0] += weight / Double(item.title.origin.count)
                }
            }
            if item.event >= 0.6 && (item.eventOnly || item.started || item.finished) {
                for genre in item.title.genres {
                    eventTotals["\(item.title.language):\(genre)", default: 0] += item.event
                }
            }
        }
        var combined = [String: (sum: Double, count: Double)]()
        for credit in creditTotals.keys.sorted(by: { ($0.key, $0.role.rawValue, $0.billing, $0.name) < ($1.key, $1.role.rawValue, $1.billing, $1.name) }) {
            guard let score = creditTotals[credit] else { continue }
            let key = "\(credit.key):\(credit.role.rawValue)"
            combined[key, default: (0, 0)].sum += score.sum
            combined[key, default: (0, 0)].count += score.count
        }
        affinity = combined.mapValues { $0.sum / ($0.count + tuning.shrinkage) }
        let learned = affinity
        people = creditTotals.mapValues { $0.sum / ($0.count + tuning.shrinkage) }
        roleWeights = Dictionary(uniqueKeysWithValues: Role.allCases.map { role in
            let reliabilities = learned.filter { $0.key.hasSuffix(":\(role.rawValue)") }.map { abs($0.value) }.sorted(by: >)
            let evidence = mean(Array(reliabilities.prefix(6)))
            return (role, role.prior * (0.72 + min(0.90, evidence * 1.25)) * tuning.roleScales[role, default: 1])
        })
        genreTaste = genreTotals.mapValues { $0.reduce(0, +) / (Double($0.count) + tuning.shrinkage) }
        languages = languageTotals
        industries = industryTotals
        self.positiveCredits = positiveCredits
        eventAffinity = eventTotals.mapValues { log1p($0) }
        let learnedClusters = Self.cluster(sorted.filter { $0.score > 0.12 || $0.comfort > 0.35 }, now: now)
        clusters = learnedClusters.filter { !snapshot.controls.mutedGroups.contains($0.label) }
        lastFinished = visible.last { $0.signal == .finish || $0.signal == .rewatch }.flatMap { snapshot.titles[$0.title] }
        let occasion = visible.filter { $0.signal == .finish && Self.weekend($0.date, offset: $0.timezoneOffsetMinutes) == Self.weekend(now) }
        contextualTV = (Double(occasion.filter { $0.title.kind == .tv }.count) + 2) / (Double(occasion.count) + 4)
    }

    static func weekend(_ date: Date, offset: Int? = nil) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = offset.flatMap { TimeZone(secondsFromGMT: $0 * 60) } ?? .current
        return calendar.isDateInWeekend(date)
    }

    private static func cluster(_ samples: [Item], now: Date) -> [Cluster] {
        var clusters = [Cluster]()
        let ordered = samples.sorted {
            let left = $0.score + $0.comfort
            let right = $1.score + $1.comfort
            return left == right ? $0.title.id < $1.title.id : left > right
        }
        for sample in ordered {
            let candidate = clusters.indices.map { index in
                (index, contentSimilarity(clusters[index].representative, sample.title))
            }.max { $0.1 < $1.1 }
            let activity = sample.activity ?? sample.last
            let mass = (max(0, sample.score) + sample.comfort * 0.55) * exp2(-max(0, days(now, since: activity)) / 240)
            if let (index, similarity) = candidate, similarity >= 0.48 || clusters.count >= 12 {
                clusters[index].mass += mass
                if clusters[index].samples.count < 12 { clusters[index].samples.append(sample) }
            } else {
                let title = sample.title
                let label = title.anime ? "Anime \(title.slotGenre)" : "\(languageName(title.language)) \(title.slotGenre)"
                clusters.append(Cluster(label: label.trimmingCharacters(in: .whitespaces), samples: [sample], mass: mass))
            }
        }
        return clusters.sorted { $0.mass == $1.mass ? $0.representative.id < $1.representative.id : $0.mass > $1.mass }
    }
}

func languageName(_ code: String) -> String {
    Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code
}

struct ContentSignature {
    let genres: Set<String>
    let keywords: Set<String>
    let embedding: [Float]
    let language: String
    let kind: TitleID.Kind
    let anime: Bool

    init(_ title: Title) {
        genres = Set(title.genres)
        keywords = Set(title.keywords)
        embedding = title.embedding
        language = title.language
        kind = title.id.kind
        anime = title.anime
    }

    func similarity(to other: Self) -> Double {
        func overlap(_ left: Set<String>, _ right: Set<String>) -> Double {
            guard !left.isEmpty, !right.isEmpty else { return 0 }
            let count = left.count <= right.count ? left.reduce(0) { $0 + (right.contains($1) ? 1 : 0) }
                : right.reduce(0) { $0 + (left.contains($1) ? 1 : 0) }
            return Double(count) / sqrt(Double(left.count * right.count))
        }
        var dot = Float(0)
        if !embedding.isEmpty && embedding.count == other.embedding.count {
            vDSP_dotpr(embedding, 1, other.embedding, 1, &dot, vDSP_Length(embedding.count))
        }
        let cosine = Double(dot)
        return 0.34 * overlap(genres, other.genres) + 0.24 * overlap(keywords, other.keywords)
            + 0.19 * bounded(cosine) + (language == other.language && !language.isEmpty ? 0.12 : 0)
            + (kind == other.kind ? 0.06 : 0) + (anime && other.anime ? 0.12 : 0)
    }
}

func contentSimilarity(_ a: Title, _ b: Title) -> Double {
    ContentSignature(a).similarity(to: ContentSignature(b))
}
