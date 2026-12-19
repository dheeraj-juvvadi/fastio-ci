import Foundation

struct EditorialTaste {
    private struct Evidence {
        var sum = 0.0
        var count = 0.0
        mutating func add(_ value: Double, weight: Double = 1) {
            sum += weight * value
            count += weight
        }
    }

    struct Slot {
        let label: String
        let language: String
        let kind: TitleID.Kind
        let anime: Bool
        let traits: Set<String>
        let samples: [ContentSignature]
        let affinity: Double

        func matches(_ title: Title) -> Bool {
            guard title.language == language, title.id.kind == kind, title.anime == anime,
                  !traits.isDisjoint(with: title.editorialTraits) else { return false }
            let signature = ContentSignature(title)
            return samples.contains { $0.similarity(to: signature) >= 0.36 }
        }
    }

    let people: [String: Double]
    let bannerIndustries: [String: Double]
    private let negative: [String: Double]
    private let evidence: [TitleID: Double]
    private let animeTraits: [String: Double]
    private let animeCombinations: [Set<String>]
    private let animeContexts: Set<String>
    private let series: [ContentSignature]
    private let seriesCredits: [String: Int]

    init(taste: Taste, now: Date, shrinkage: Double) {
        let sorted = taste.items.values.sorted { $0.title.id < $1.title.id }
        let ratings = sorted.compactMap { taste.grouped[$0.title.id]?.last { $0.signal == .rating }?.value }
        let center = Set(ratings).count > 1 ? taste.ratingMean : 3.5
        var evidence = [TitleID: Double]()
        var people = [String: Evidence]()
        var banners = [String: Evidence]()
        var signals = [String: Evidence]()
        var anime = [String: Evidence]()
        var animeCombinations = [Set<String>]()
        var series = [ContentSignature]()
        var seriesCredits = [String: Int]()
        for item in sorted {
            let title = item.title
            let events = taste.grouped[title.id] ?? []
            let rating = events.last { $0.signal == .rating }?.value
            let abandoned = events.last { $0.signal == .abandon && $0.value < 0.2 }.map { exit in
                !events.contains {
                    $0.date >= exit.date && ($0.signal == .finish || $0.signal == .rewatch ||
                        $0.signal == .progress && $0.value >= 0.2)
                }
            } ?? false
            guard rating != nil || abs(item.score) > 0.05 || abandoned else { continue }
            let value = rating.map { $0 - center } ?? max(-1.5, min(0.65, item.score))
            let outcome = item.rejected || abandoned ? min(-1.4, value) : value
            evidence[title.id] = outcome
            let activeSeries = title.id.kind == .tv && item.finished && outcome > 0.12 &&
                (0...180).contains(days(now, since: item.activity ?? item.last))
            for key in title.antiTasteKeys { signals[key, default: Evidence()].add(outcome) }
            for credit in Dictionary(grouping: title.credits, by: \.affinityKey).values.compactMap(\.first) {
                if rating != nil || outcome < 0 {
                    people[credit.affinityKey, default: Evidence()].add(outcome, weight: credit.weight)
                    if credit.role == .banner && title.id.kind == .movie && !title.language.isEmpty {
                        for country in Set(title.origin) {
                            banners["\(credit.key):\(title.language):\(country)", default: Evidence()].add(outcome)
                        }
                    }
                }
                if activeSeries {
                    seriesCredits[credit.affinityKey, default: 0] += 1
                }
            }
            if activeSeries {
                series.append(ContentSignature(title))
            }
            if title.anime && (item.finished || outcome > 0.12) {
                let animeOutcome = rating == nil && item.finished && !item.rejected && !abandoned ? max(0.25, outcome) : outcome
                let traits = title.animeTraits
                for trait in traits { anime[trait, default: Evidence()].add(animeOutcome) }
                if animeOutcome > 0.12 { animeCombinations.append(traits) }
            }
        }
        self.evidence = evidence
        self.series = series
        self.seriesCredits = seriesCredits
        self.people = people.mapValues { $0.sum / ($0.count + shrinkage) }
        bannerIndustries = banners.filter { $0.value.count >= 3 }.mapValues { $0.sum / ($0.count + shrinkage) }
        negative = signals.merging(people, uniquingKeysWith: { _, role in role })
            .mapValues { min(0, $0.sum / ($0.count + shrinkage)) }.filter { $0.value < -0.12 }
        let animeWeights = anime.mapValues { $0.sum / ($0.count + shrinkage) }
        animeTraits = animeWeights
        self.animeCombinations = animeCombinations
        let counts = animeCombinations.reduce(into: [String: Int]()) { counts, traits in
            for trait in traits { counts[trait, default: 0] += 1 }
        }
        animeContexts = Set(counts.keys.filter {
            !($0.hasPrefix("genre:") || $0 == "parody") &&
                counts[$0, default: 0] >= 2 && animeWeights[$0, default: 0] > 0.06
        })
    }

    func aversion(_ title: Title) -> Double {
        guard !negative.isEmpty else { return 0 }
        let traits = title.antiTasteKeys.compactMap { negative[$0] }.sorted()
        let person = title.credits.compactMap { credit in
            negative[credit.affinityKey].map { $0 * credit.weight * (credit.role == .banner ? 0.35 : 1) }
        }.min() ?? 0
        return -min(traits.first ?? 0, person) - 0.3 * (traits.dropFirst().first ?? 0)
    }

    func matchesSeries(_ title: Title, credit: Credit) -> Bool {
        guard seriesCredits[credit.affinityKey, default: 0] >= 2 else { return false }
        let signature = ContentSignature(title)
        return series.contains { signature.similarity(to: $0) >= 0.44 }
    }

    func supportsBanner(_ credit: Credit, title: Title) -> Bool {
        title.id.kind == .movie && title.origin.contains { country in
            bannerIndustries["\(credit.key):\(title.language):\(country)", default: 0] >= 0.28
        }
    }

    func animeFit(_ title: Title) -> Double? {
        let traits = title.animeTraits
        let learned = animeTraits.filter { $0.value > 0.04 }
        if !animeContexts.isEmpty && animeContexts.isDisjoint(with: traits) { return nil }
        guard !learned.isEmpty else { return 0.4 }
        let specific = learned.filter { !$0.key.hasPrefix("genre:") && $0.value > 0.12 }
        let bestSpecific = specific.values.max() ?? 0
        let core = specific.filter { $0.value >= max(0.12, bestSpecific * 0.65) }
        let matches = core.keys.filter(traits.contains)
        if animeContexts.isEmpty && !core.isEmpty && matches.isEmpty { return nil }
        let mass = learned.filter { traits.contains($0.key) }.values.sorted(by: >)
        guard let strongest = mass.first else { return nil }
        let combination = animeCombinations.map { learned in
            let extra = learned.intersection(traits).filter { !$0.hasPrefix("genre:") }.count
            return Double(min(3, extra)) * 0.15
        }.max() ?? 0
        let repulsion = traits.map { min(0, animeTraits[$0, default: 0]) }.min() ?? 0
        return max(0, strongest + 0.5 * mass.dropFirst().prefix(3).reduce(0, +) + combination + repulsion)
    }

    func slots(taste: Taste, now: Date, shrinkage: Double) -> [Slot] {
        taste.clusters.compactMap { cluster in
            guard cluster.mass >= 0.65,
                  cluster.samples.contains(where: { (0...180).contains(days(now, since: $0.activity ?? $0.last)) }) ||
                    taste.controls.pinnedGroups.contains(cluster.label) else { return nil }
            let representative = cluster.representative
            let members = cluster.samples.filter {
                $0.title.language == representative.language && $0.title.id.kind == representative.id.kind &&
                    $0.title.anime == representative.anime && evidence[$0.title.id, default: 0] > 0
            }
            guard members.count >= 2 else { return nil }
            let counts = members.flatMap { $0.title.editorialTraits }.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
            let dominant = counts.filter { $0.value >= max(2, (members.count + 1) / 2) }.keys.sorted {
                let a = counts[$0, default: 0], b = counts[$1, default: 0]
                return a == b ? $0 < $1 : a > b
            }
            let distinct = dominant.filter { !$0.hasPrefix("genre:") && $0 != "anime-comedy" }
            let specific = distinct.isEmpty && dominant.contains("anime-comedy") ? ["anime-comedy"] : distinct
            let traits = Set(specific.prefix(1))
            guard !traits.isEmpty else { return nil }
            let signatures = members.map { ContentSignature($0.title) }
            let outcomes = taste.items.values.sorted { $0.title.id < $1.title.id }.compactMap { item -> Double? in
                guard item.title.language == representative.language, item.title.id.kind == representative.id.kind,
                      item.title.anime == representative.anime, !traits.isDisjoint(with: item.title.editorialTraits),
                      signatures.contains(where: { $0.similarity(to: ContentSignature(item.title)) >= 0.36 }) else { return nil }
                return evidence[item.title.id]
            }
            let affinity = outcomes.reduce(0, +) / (Double(outcomes.count) + shrinkage)
            guard affinity > 0 else { return nil }
            let names = specific.prefix(1).map { trait in
                trait == "anime-comedy" ? "Comedy" : trait.replacingOccurrences(of: "-", with: " ").capitalized
            }
            let prefix = representative.anime ? "Anime" : languageName(representative.language)
            let label = "\(prefix) \(names.joined(separator: " & "))"
            guard !taste.controls.mutedGroups.contains(label) else { return nil }
            return Slot(label: label, language: representative.language, kind: representative.id.kind,
                        anime: representative.anime, traits: traits, samples: signatures, affinity: affinity)
        }
    }
}

extension Title {
    var editorialTraits: Set<String> {
        let generic: Set<String> = ["anime", "sequel", "prequel", "male protagonist", "female protagonist",
            "based on manga", "based on novel or book", "based on comic", "live action and animation"]
        let tags = keywords.map { $0.lowercased() }.filter {
            $0.contains(" ") && !generic.contains($0) && !$0.hasPrefix("based on ")
        }
        return emotionalRegister.union(tags).union(anime ? animeTraits : [])
    }

    var antiTasteKeys: Set<String> {
        let genre = genres.map { "genre:\(language):\($0)" }
        let tags = keywords.map { "tag:\(id.kind.rawValue):\($0.lowercased())" }
        return Set(genre + tags + Array(emotionalRegister) + Array(anime ? animeTraits : []).filter { !$0.hasPrefix("genre:") })
    }

    var animeTraits: Set<String> {
        let text = (keywords.joined(separator: " ") + " " + overview).lowercased()
        let families: [(String, [String])] = [
            ("slice-of-life", ["slice of life", "slice-of-life", "everyday life", "ordinary life", "daily life"]),
            ("school-life", ["school life", "school-life", "high school", "middle school", "school comedy", "school setting", "school students", "school club", "student council", "classmate", "boarding school", "magic school"]),
            ("isekai", ["isekai", "another world", "parallel world", "reincarnat", "transported to a"]),
            ("parody", ["parody", "satire", "gag humor", "slapstick"]),
            ("found-family", ["found family", "surrogate family"]),
            ("sports", ["sports", "athlete", "tournament"]),
            ("supernatural", ["supernatural", "psychic", "spirits"]),
            ("workplace", ["workplace", "office life", "work life", "co-workers"])
        ]
        return Set(genres.filter { $0 != "Animation" }.map { "genre:\($0)" } +
            families.filter { family, aliases in
                aliases.contains(where: text.contains) ||
                    family == "school-life" && keywords.contains { $0.lowercased() == "school" }
            }.map(\.0))
    }
}

struct EditorialMarket {
    struct Entry {
        let id: TitleID
        let language: String
        let popularity: Double
        let votes: Double
    }

    let canonicalReach: [TitleID: Double]
    let gemCutoff: [String: Double]
    let largestLanguage: String?

    init(_ entries: [Entry]) {
        func canonicalBy(_ value: KeyPath<Entry, Double>, share: Double) -> [(TitleID, Double)] {
            let measured = entries.filter { $0[keyPath: value] > 0 }.sorted {
                let a = $0[keyPath: value], b = $1[keyPath: value]
                return a == b ? $0.id < $1.id : a > b
            }
            guard measured.count >= 100 else { return [] }
            let count = Int(Double(measured.count) * share)
            let cutoff = measured[count - 1][keyPath: value]
            // A tie crossing the boundary cannot classify the entire tied group as canonical.
            let strict = measured.indices.contains(count) && measured[count][keyPath: value] == cutoff
            let canonical = strict ? measured.prefix { $0[keyPath: value] > cutoff } : measured.prefix(count)
            return canonical.map { entry in
                let reach = entry[keyPath: value]
                return (entry.id, reach / (reach + cutoff))
            }
        }
        // Vote counts keep familiar catalogue titles identifiable after their daily popularity fades.
        let currentReach = canonicalBy(\.popularity, share: 0.01)
        let catalogueReach = canonicalBy(\.votes, share: 0.025)
        canonicalReach = Dictionary(currentReach + catalogueReach, uniquingKeysWith: max)
        let languages = Dictionary(grouping: entries.filter { !$0.language.isEmpty }, by: \.language)
        largestLanguage = languages.max { ($0.value.count, $0.key) < ($1.value.count, $1.key) }?.key
        gemCutoff = languages.compactMapValues { entries in
            let popularity = entries.map(\.popularity).filter { $0 > 0 }.sorted()
            guard popularity.count >= 5 else { return nil }
            let count = Int(Double(popularity.count) * 0.40)
            let cutoff = popularity[count - 1]
            return popularity[count] == cutoff ? popularity.last { $0 < cutoff } : cutoff
        }
    }
}
