import Foundation

struct FeatureVector {
    static let count = 13
    var values: [Double]
    var cluster: String
    var thread: String?
    var known: Bool
    var registerFit: Double
    var repeatedCredit: Bool
    var sequelMoment: Double

    var personalValues: [Double] {
        var personal = values
        personal[7] -= sequelMoment
        personal[8] = 0
        return personal
    }
    var personal: Double { values[1] }
    var person: Double { values[2] }
    var community: Double { values[3] }
    var moment: Double { values[7] }
    var comfort: Double { values[10] }
    var event: Double { values[11] }
}

struct FeatureIndex {
    let taste: Taste
    let snapshot: Snapshot
    let now: Date
    let edges: [TitleID: [Int]]
    let communityWeights: [Double]
    let humanCommunity: [Bool]
    let satisfactionEvidence: Double
    let trend: [TitleID: Double]
    let animeTrend: [TitleID: Double]
    let qualityGroups: [String: Double]
    let music: MusicAffinity
    let samples: [(label: String, mass: Double, entries: [(TitleID, ContentSignature, Double, Double)])]
    let knownFranchises: Set<String>
    let registerTaste: [String: Double]
    let popularityGroups: [String: (mean: Double, spread: Double)]
    let twinTrend: [TitleID: Double]
    let universeEntries: Set<String>
    let unverifiedCollectionStarts: [Int: TitleID]
    let franchiseRefreshes: Set<TitleID>
    let editorial: EditorialTaste?
    let canonicalReach: [TitleID: Double]
    var canonical: Set<TitleID> { Set(canonicalReach.keys) }
    let supportedFormats: Set<ViewingFormat>
    let scaleEvidence: Set<ScaleTrait>
    let premiumScaleEvidence: Bool
    let gemPopularity: [String: Double]
    let largestMarket: String?
    let periods: [TitleID: TastePeriod]

    init(_ snapshot: Snapshot, now: Date, tuning: Tuning, groupMarket: Bool = true, editorial: Bool = true, editorialMarket: Bool = true) {
        self.snapshot = snapshot
        self.now = now
        let taste = Taste(snapshot, now: now, tuning: tuning)
        self.taste = taste
        periods = editorial && groupMarket && editorialMarket
            ? TastePeriod.matches(taste: taste, titles: snapshot.titles, now: now) : [:]
        self.editorial = editorial && groupMarket ? EditorialTaste(taste: taste, now: now, shrinkage: tuning.shrinkage) : nil
        var formats = Set<ViewingFormat>()
        var scale = Set<ScaleTrait>()
        var premiumScale = false
        if editorial && groupMarket && editorialMarket {
            for item in taste.items.values where !item.rejected && !item.eventOnly {
                let events = taste.grouped[item.title.id] ?? []
                let rating = events.last { $0.signal == .rating }?.value
                let liked = events.last { [.like, .moreLikeThis].contains($0.signal) }?.value ?? 0
                let positive = item.score > 0.12 || liked > 0 ||
                    rating.map { $0 >= max(3.5, taste.ratingMean) } == true
                if positive {
                    var evidence = item.title.viewingFormats
                    if liked <= 0, rating == nil,
                       !events.contains(where: { $0.signal == .rewatch }) {
                        evidence.remove(.kids)
                    }
                    formats.formUnion(evidence)
                }
                guard item.title.id.kind == .movie, (item.title.runtime ?? 0) >= 120,
                      item.title.viewingFormats.isEmpty else { continue }
                let traits = item.title.scaleTraits
                if positive || (item.event >= 0.6 && (rating ?? 3.5) >= 3.5 && item.score >= 0) {
                    scale.formUnion(traits)
                    premiumScale = premiumScale || item.premium && !traits.isEmpty
                }
            }
        }
        supportedFormats = formats
        scaleEvidence = scale
        premiumScaleEvidence = premiumScale
        samples = taste.clusters.map { cluster in
            (cluster.label, min(1.15, 0.72 + log1p(cluster.mass) * 0.14), cluster.samples.map { sample in
                (sample.title.id, ContentSignature(sample.title), bounded(0.68 + sample.score * 0.30, 1.23),
                 sample.title.lightRegister ? sample.comfort : 0)
            })
        }
        music = MusicAffinity(snapshot.music)
        knownFranchises = Set(taste.items.values.filter(\.known).flatMap { $0.title.franchiseKeys })
        universeEntries = Set(taste.items.values.filter { $0.finished && $0.score > 0.12 }.compactMap { $0.title.sharedUniverse })
        var registers = [String: Double]()
        for item in taste.items.values where item.score > 0.12 {
            for register in item.title.emotionalRegister { registers[register, default: 0] += item.score }
        }
        registerTaste = registers
        var starts = [Int: Title]()
        for title in snapshot.titles.values where !title.detailed && title.collectionPosition == nil {
            guard let collection = title.franchise, let release = title.release else { continue }
            if let earlier = starts[collection], (earlier.release ?? .distantFuture, earlier.id) <= (release, title.id) { continue }
            starts[collection] = title
        }
        unverifiedCollectionStarts = starts.mapValues(\.id)
        franchiseRefreshes = snapshot.historical ? [] : Set(snapshot.titles.values.compactMap { sequel in
            guard let release = sequel.theatricalIndia ?? sequel.release, (0...7).contains(days(release, since: now)) else { return nil }
            return sequel.predecessor
        })
        var edges = [TitleID: [Int]]()
        let history = snapshot.communities.filter { $0.observed.map { $0 <= now } ?? true }
        let current = Dictionary(history.map { ($0.id, $0) }, uniquingKeysWith: { earlier, later in
            (earlier.observed ?? .distantPast) < (later.observed ?? .distantPast) ? later : earlier
        })
        let groups = current.values.sorted { $0.id < $1.id }
        humanCommunity = groups.map { $0.source.human }
        let attributions = snapshot.events.filter { $0.date <= now && $0.impression != nil && [.finish, .abandon, .notInterested].contains($0.signal) }
        satisfactionEvidence = Double(Set(attributions.compactMap(\.impression)).count)
        for (index, group) in groups.enumerated() {
            let members = Set(group.titles + (group.anchor.map { [$0] } ?? []))
            for title in members { edges[title, default: []].append(index) }
        }
        self.edges = edges
        let direct = groups.map { group in
            let memberScores = Set(group.titles + (group.anchor.map { [$0] } ?? [])).compactMap { taste.items[$0]?.score }
            let anchor = group.anchor.flatMap { taste.items[$0]?.score } ?? 0
            let positives = memberScores.filter { $0 > 0.12 }.count
            let scale = group.source == .letterboxdList && positives < 2 ? 0.38 : 1
            return group.source.weight * scale * (anchor * 0.46 + memberScores.reduce(0, +) / sqrt(Double(max(3, group.titles.count))))
        }
        communityWeights = groups.enumerated().map { index, group in
            let anchorEdges = group.anchor.flatMap { edges[$0] } ?? []
            let indirect = anchorEdges.filter { $0 != index }.map { direct[$0] }.max() ?? 0
            return direct[index] + 0.20 * group.source.weight * max(0, indirect)
        }
        let recent = snapshot.trends.filter { $0.date <= now && days(now, since: $0.date) <= 28 }
        var trend = [TitleID: Double]()
        var animeTrend = [TitleID: Double]()
        var weeklyAnime = [TitleID: Double]()
        var twins = [TitleID: Double]()
        let trendSources = Dictionary(grouping: recent) { "\($0.title):\($0.source)" }
        for sequence in trendSources.values {
            let ordered = sequence.sorted { $0.date > $1.date }
            guard let last = ordered.first else { continue }
            let prior = ordered.first { days(last.date, since: $0.date) >= 1 }?.strength ?? last.strength * 0.75
            let velocity = max(0, last.strength - prior)
            let importance = last.source == "following" ? 2.1 : last.source == "twin" ? 1.6 : 1
            let magnitude = importance * (last.strength * 0.40 + velocity * 1.45)
            let current = magnitude * exp2(-days(now, since: last.date) / 7)
            trend[last.title, default: 0] += current
            if last.source == "twin" || last.source == "following" { twins[last.title, default: 0] += current }
            if last.source == "anilist" || last.source == "animeKarma" {
                animeTrend[last.title, default: 0] += current
            }
            if last.source == "tmdb-week", snapshot.titles[last.title]?.anime == true,
               days(now, since: last.date) <= 7 {
                weeklyAnime[last.title, default: 0] += current
            }
        }
        self.trend = trend
        // A profile may have the existing weekly feed but no community
        // integration. Only use its real anime entries in that case.
        self.animeTrend = animeTrend.isEmpty ? weeklyAnime : animeTrend
        twinTrend = twins
        var popularity = [String: (sum: Double, squares: Double, count: Double)]()
        if groupMarket && tuning.popularityWeight > 0 {
            for title in snapshot.titles.values where title.popularity > 0 && title.release.map({ $0 <= now }) == true &&
                (!snapshot.historical || title.marketObservedAt.map { $0 <= now } == true) {
                let value = log1p(title.popularity)
                popularity[title.language, default: (0, 0, 0)].sum += value
                popularity[title.language, default: (0, 0, 0)].squares += value * value
                popularity[title.language, default: (0, 0, 0)].count += 1
            }
        }
        popularityGroups = popularity.mapValues { totals in
            let average = totals.sum / totals.count
            return (average, max(0.5, sqrt(max(0, totals.squares / totals.count - average * average))))
        }
        let market: EditorialMarket
        if editorial && groupMarket && editorialMarket {
            if !snapshot.historical, let stored = snapshot.editorialMarket {
                market = stored
            } else {
                market = EditorialMarket(snapshot.titles.values.compactMap { title in
                    guard title.release.map({ $0 <= now }) == true,
                          !snapshot.historical || title.marketObservedAt.map({ $0 <= now }) == true else { return nil }
                    return EditorialMarket.Entry(id: title.id, language: title.language,
                                                 popularity: title.popularity, votes: Double(title.votes))
                })
            }
        } else {
            market = EditorialMarket([])
        }
        canonicalReach = market.canonicalReach
        gemPopularity = market.gemCutoff
        largestMarket = market.largestLanguage
        var groupedQuality = [String: [Double]]()
        for title in snapshot.titles.values where groupMarket && title.votes >= 20 && (title.release.map { $0 <= now } ?? true) &&
            (!snapshot.historical || title.marketObservedAt.map { $0 <= now } == true) {
            for genre in title.genres {
                groupedQuality["\(title.language):\(genre)", default: []].append(title.quality)
            }
        }
        qualityGroups = groupedQuality.mapValues { qualities in
            let sorted = qualities.sorted()
            return (sorted[sorted.count / 3] * Double(sorted.count) + 6.1 * 12) / Double(sorted.count + 12)
        }
    }

    func quality(_ title: Title) -> Double {
        guard !snapshot.historical || title.marketObservedAt.map({ $0 <= now }) == true else { return 6.5 }
        return title.quality
    }

    func popularityTieBreak(_ title: Title, weight: Double) -> Double {
        guard weight > 0, title.popularity > 0,
              !snapshot.historical || title.marketObservedAt.map({ $0 <= now }) == true, let local = popularityGroups[title.language] else { return 0 }
        let relative = (log1p(title.popularity) - local.mean) / local.spread
        return min(0.025, weight) * max(-1, min(1, relative / 2))
    }

    func languageFit(_ title: Title) -> Double {
        let largest = taste.languages.values.max() ?? 0
        guard largest > 0 else { return 0 }
        let mass = taste.languages[title.language, default: 0]
        let industry = title.origin.map { taste.industries["\(title.language):\($0)", default: 0] }.max() ?? 0
        return sqrt(mass / largest) * 0.88 + sqrt(industry / largest) * 0.12
    }

    func qualityFloor(_ title: Title) -> Double {
        let bars = title.genres.compactMap { qualityGroups["\(title.language):\($0)"] }
        return max(5.8, bars.isEmpty ? 6.1 : mean(bars) - 0.28)
    }

    func features(_ title: Title) -> FeatureVector {
        var similarity = 0.0
        var comfort = 0.0
        let light = title.lightRegister
        let register = title.emotionalRegister
        let registerFit = register.map { bounded(registerTaste[$0, default: 0] / 4) }.max() ?? 0
        var cluster = title.anime ? "Anime" : "\(languageName(title.language)) \(title.genre)"
        let signature = ContentSignature(title)
        for group in samples {
            for (id, sample, strength, comfortEvidence) in group.entries where id != title.id {
                let fit = sample.similarity(to: signature)
                let value = fit * group.mass * strength
                if value > similarity {
                    similarity = value
                    cluster = group.label
                }
                if light && comfortEvidence > 0 && title.language == sample.language &&
                    (id.kind == title.id.kind || title.anime && sample.anime) {
                    comfort = max(comfort, fit * comfortEvidence)
                }
            }
        }
        let music = music.fit(title, now: now)
        var credits = [(credit: Credit, score: Double)]()
        for credit in title.credits {
            let key = "\(credit.key):\(credit.role.rawValue)"
            let pin: Double = snapshot.controls.pinnedPeople.contains(credit.id) && credit.role != .banner ? 0.65 : 0
            let fit: Double = (taste.affinity[key] ?? 0) + pin
            let weight: Double = taste.roleWeights[credit.role] ?? credit.role.prior
            let role = credit.role == .banner ? 0.28 : credit.role == .cast ? 0.66 : 1
            credits.append((credit, credit.weight * fit * weight * role))
        }
        credits.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            let a = $0.credit, b = $1.credit
            return (a.key, a.role.rawValue, a.billing, a.name) < (b.key, b.role.rawValue, b.billing, b.name)
        }
        var person = 0.0
        var countedPeople = Set<String>()
        for credit in credits where credit.score > 0 && countedPeople.count < 3 {
            if countedPeople.insert(credit.credit.key).inserted { person += min(1, credit.score) / Double(countedPeople.count) }
        }
        let repeatedCredit = editorial != nil && credits.contains { credit, score in
            score > 0.12 && credit.role != .banner &&
                taste.positiveCredits[credit.affinityKey, default: 0] >= 2 &&
                (editorial?.people[credit.affinityKey] ?? 0) > 0.08
        }
        let negativePerson = credits.last.map { min(0, $0.1) } ?? 0
        let related = edges[title.id] ?? []
        let people = related.filter { humanCommunity[$0] }.map { communityWeights[$0] }.sorted(by: >)
        let machines = related.filter { !humanCommunity[$0] }.map { communityWeights[$0] }.sorted(by: >)
        let crowd = people.filter { $0 > 0 }.prefix(3).enumerated().reduce(0.0) { $0 + $1.element / Double($1.offset + 1) }
        let graph = machines.filter { $0 > 0 }.prefix(2).enumerated().reduce(0.0) { $0 + $1.element / Double($1.offset + 1) }
        let opposition = abs(min(0, people.last ?? 0, (machines.last ?? 0) * 0.45))
        let community = min(1.7, crowd * 0.90 + bounded(graph * 0.30, 0.32) - opposition * 0.30)
        let language = languageFit(title)
        let item = taste.items[title.id]
        let known = item?.known == true || title.franchiseKeys.contains(where: knownFranchises.contains)
        let observedMarket = !snapshot.historical || title.marketObservedAt.map { $0 <= now } == true
        let primary = observedMarket ? title.theatricalIndia ?? title.release : title.release
        let releaseAge = primary.map { days(now, since: $0) } ?? 365
        let digitalAge = observedMarket ? title.digitalRelease.map { days(now, since: $0) } ?? 365 : 365
        let episodeAge = observedMarket ? title.nextEpisode.map { abs(days(now, since: $0)) } ?? 365 : 365
        let timing = max(exp(-abs(releaseAge) / 21), exp(-abs(digitalAge) / 5), 0.7 * exp(-episodeAge / 3))
        let recentCopy = item?.premiumArrival.map { delta in exp(-max(0, days(now, since: delta)) / 5) } ?? 0
        let sequel = franchiseRefreshes.contains(title.id) ? 0.23 : 0
        let timely = timing + 0.55 * trend[title.id, default: 0] + seasonBoost(title) + music.timing + recentCopy * 0.4
        let moment = bounded(timely + sequel, 2)
        let prior = (quality(title) - 6.0) / 3
        let available = (item?.cached == true ? 0.7 : 0) + (item?.premium == true ? 0.3 : 0)
        let event = title.genres.map { taste.eventAffinity["\(title.language):\($0)", default: 0] }.max() ?? 0
        let previous = taste.lastFinished.flatMap { taste.items[$0.id] }
        let freshlyFinished = previous?.activity.map { now.timeIntervalSince($0) < 1_800 } == true
        let genre = Set(title.genres)
        let lighter = genre.contains("Comedy") || genre.contains("Family")
        let afterHeavy = freshlyFinished && (previous?.title.genres.contains("Thriller") == true || (previous?.title.runtime ?? 0) >= 145)
        let session = (item?.sessionInterest ?? 0) + (afterHeavy && lighter ? 0.15 : 0)
        let pins = snapshot.controls.pinnedGroups
        let pinned = pins.contains(cluster) || (!pins.isEmpty && pins.contains(title.tasteGroup)) ? 0.22 : 0
        let thread: String?
        if let best = credits.first, best.1 > (best.credit.role == .banner ? 0.36 : 0.22) {
            thread = "\(best.0.role.rawValue) · \(best.0.name)"
        } else if community > 0.42 || graph > 0.60 {
            thread = "Shared viewing community"
        } else if registerFit >= 0.65 && similarity >= 0.27 {
            thread = "Shared emotional register"
        } else {
            thread = nil
        }
        return FeatureVector(values: [
            1, bounded(similarity + pinned, 1.3), bounded(person + music.affinity, 1.7), max(-1, community), language, prior,
            available, moment, known ? 1 : 0, negativePerson,
            light ? max(taste.behavior.due(title.id, now: now), comfort * (title.id.kind == .tv ? taste.contextualTV + 0.55 : 1)) : 0,
            bounded(event / 3), session
        ], cluster: cluster, thread: thread, known: known, registerFit: registerFit, repeatedCredit: repeatedCredit,
           sequelMoment: moment - bounded(timely, 2))
    }

    func passesQuality(_ title: Title, _ features: FeatureVector) -> Bool {
        if editorial != nil && !snapshot.historical {
            let floor = qualityFloor(title)
            return quality(title) >= floor && (title.votes >= 20 || title.vote >= floor ||
                (title.letterboxdVotes ?? 0) >= 20)
        }
        let softSpot = title.genres.contains { taste.genreTaste["\(title.language):\($0)", default: 0] > 0.5 }
        return quality(title) >= qualityFloor(title) || features.person >= 0.62 || softSpot
    }

    func passed(_ title: Title, _ features: FeatureVector) -> Bool {
        let item = taste.items[title.id]
        guard item?.rejected != true, item?.resting != true, item?.snoozed != true,
              !snapshot.controls.mutedGroups.contains(features.cluster),
              !snapshot.controls.mutes(title)
        else { return false }
        if let predecessor = title.predecessor {
            guard let earlier = taste.items[predecessor], earlier.finished,
                  earlier.score > 0.12,
                  taste.grouped[predecessor]?.contains(where: {
                      $0.signal == .rating && $0.value >= max(3.5, taste.ratingMean) ||
                      [.like, .moreLikeThis, .rewatch].contains($0.signal) && $0.value > 0
                  }) == true else { return false }
        } else if title.collectionPosition.map({ $0 > 0 }) == true ||
                    title.collectionPosition == nil && title.sequelHint ||
                    title.collectionPosition == nil && title.franchise.map({ unverifiedCollectionStarts[$0] != title.id }) == true {
            return false
        } else if let universe = title.sharedUniverse, title.franchise == nil,
                  !universeEntries.contains(universe) {
            return false
        }
        return passesQuality(title, features)
    }

    static let aversionLimit = 0.25

    func aversion(_ title: Title) -> Double { editorial?.aversion(title) ?? 0 }

    func underseen(_ title: Title) -> Bool {
        guard let cutoff = gemPopularity[title.language] else { return false }
        return canonicalReach[title.id] == nil && title.popularity > 0 && title.popularity <= cutoff &&
            quality(title) >= qualityFloor(title)
    }

    func hiddenGem(_ pick: Recommendation, loveCutoff: Double) -> Bool {
        !pick.known && pick.lane != .event && underseen(pick.title) &&
            pick.probabilities[.highRating, default: 0] >= loveCutoff
    }

    func supportsFormat(_ title: Title) -> Bool {
        title.viewingFormats.isSubset(of: supportedFormats)
    }

    func bigScreen(_ title: Title) -> Bool {
        guard title.id.kind == .movie, (title.runtime ?? 0) >= 120, title.viewingFormats.isEmpty,
              quality(title) >= max(7, qualityFloor(title)) else { return false }
        return !scaleEvidence.isDisjoint(with: title.scaleTraits) ||
            premiumScaleEvidence && taste.items[title.id]?.premium == true
    }

    func passesObviousness(_ title: Title, features: FeatureVector, love: Double, cutoff: Double, tuning: Tuning) -> Bool {
        guard let reach = canonicalReach[title.id] else { return true }
        return love >= cutoff && features.thread != nil && tuning.threadStrength * personalThread(features) > reach
    }

    func personalThread(_ f: FeatureVector) -> Double {
        f.person * (0.25 + 0.75 * f.registerFit) * (0.25 + 0.75 * f.values[4])
    }

    private func seasonBoost(_ title: Title) -> Double {
        guard let release = title.release, abs(days(now, since: release)) <= 30 else { return 0 }
        let date = Calendar(identifier: .gregorian).dateComponents([.month, .day], from: release)
        guard let month = date.month, let day = date.day else { return 0 }
        if title.anime && [1, 4, 7, 10].contains(month) && day <= 15 { return 0.14 }
        if ["te", "ta", "ml", "kn", "hi"].contains(title.language), month == 1 && (10...18).contains(day) { return 0.18 }
        if ["te", "ta", "ml", "kn", "hi"].contains(title.language) {
            // Monsoon and festival periods are broad seasonal windows. Exact lunar festival
            // dates can arrive as regional release observations rather than fixed weekdays.
            if month == 10 || month == 11 || (4...6).contains(month) { return 0.07 }
        }
        if title.language == "en", (5...8).contains(month) || month == 12 || month == 2 { return 0.08 }
        return 0
    }
}

enum Ablation: String, CaseIterable {
    case full, withoutCommunity, withoutCraft, withoutTiming, withoutLanes, withoutHeavy, withoutReranking, withoutPropensity
    case withoutCraftRetrieval, withoutPopularity, withoutLanguage, withoutRegister

    static let legacy: [Self] = [.withoutCommunity, .withoutCraft, .withoutTiming, .withoutLanes, .withoutHeavy, .withoutReranking, .withoutPropensity]
}

enum RankingScope {
    case all, hiddenGems
}

public struct Recommender: Sendable {
    public init() {}

    @concurrent public func recommend(_ snapshot: Snapshot, now: Date = .now, tuning: Tuning = Tuning(), limit: Int = 30) async -> [Recommendation] {
        let job = Task(priority: .background) { rank(snapshot, now: now, tuning: tuning, limit: limit) }
        return await withTaskCancellationHandler {
            await job.value
        } onCancel: { job.cancel() }
    }

    func isRewatch(_ id: TitleID, in index: FeatureIndex) -> Bool {
        guard let item = index.taste.items[id], item.watched, !item.rejected, !item.resting, !item.snoozed,
              index.taste.grouped[id]?.contains(where: { $0.signal == .alreadySeen }) != true else { return false }
        if item.theatre {
            let rating = index.taste.grouped[id]?.last { $0.signal == .rating }?.value
            return !item.eventOnly && item.score > 0 && (rating ?? 3) >= 3 &&
                item.premiumUntil.map { $0 > index.now } == true
        }
        return item.finished && item.score > 0.15 && index.taste.behavior.due(id, now: index.now) >= 0.23
    }

    func eligible(_ title: Title, in index: FeatureIndex, allowUpcoming: Bool, allowRepeat: Bool = true) -> Bool {
        if index.taste.items[title.id]?.watched == true && !(allowRepeat && isRewatch(title.id, in: index)) {
            return false
        }
        if let released = title.release { return released <= index.now || allowUpcoming }
        return allowUpcoming || !index.snapshot.historical && title.detailed && title.votes > 25
    }

    func rank(_ snapshot: Snapshot, now: Date, tuning: Tuning, limit: Int, allowUpcoming: Bool = false,
              allowRepeat: Bool = true, ablation: Ablation = .full, fitted: MultiTask? = nil, enforcePresentationCaps: Bool = true,
              editorial: Bool = true, scope: RankingScope = .all, prepared: FeatureIndex? = nil) -> [Recommendation] {
        guard limit > 0 else { return [] }
        let index = prepared ?? FeatureIndex(snapshot, now: now, tuning: tuning, editorial: editorial)
        let model = fitted ?? MultiTask.fit(snapshot, now: now, tuning: tuning,
            usePropensity: ablation != .withoutPropensity, ratedCalibration: editorial, legacyPresentation: !editorial)
        let popularityWeight = ablation == .withoutPopularity ? 0 : tuning.popularityWeight
        let languageStrength = ablation == .withoutLanguage ? 0 : tuning.languageStrength
        let light = snapshot.titles.values.compactMap { title -> (TitleID, Double)? in
            guard eligible(title, in: index, allowUpcoming: allowUpcoming, allowRepeat: allowRepeat),
                  scope == .all || index.underseen(title),
                  ablation != .withoutCraftRetrieval || title.craftRetrieved != true ||
                    index.edges[title.id] != nil || title.release.map({ (0...60).contains(days(now, since: $0)) }) == true
            else { return nil }
            let community = ablation == .withoutCommunity ? 0 : (index.edges[title.id] ?? []).map { index.communityWeights[$0] }.max() ?? 0
            let following = ablation == .withoutCraft ? 0 : title.credits.map {
                index.taste.affinity["\($0.key):\($0.role.rawValue)", default: 0]
            }.max() ?? 0
            let language = index.languageFit(title)
            let firstRelease = snapshot.historical ? title.release : title.digitalRelease ?? title.release
            let release = firstRelease.map { abs(days(now, since: $0)) <= 60 } == true
            let broad = (index.quality(title) - 6) * 0.12 + index.popularityTieBreak(title, weight: popularityWeight)
            let moment = ablation == .withoutTiming ? 0 : index.trend[title.id, default: 0] + (release ? 0.65 : 0)
            let current = index.periods[title.id] == .current && ablation != .withoutTiming ? 0.20 : 0
            return (title.id, broad + 0.34 * community + 0.75 * following + languageStrength * language + 0.18 * moment + current)
        }.sorted { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1 }
        var pool = [Ranked]()
        var languageCandidates = [String: Int]()
        let languageLimit = index.taste.sampleCount >= 5 ? 410 : 1_200
        let needsDecile = editorial && scope == .all && !index.canonicalReach.isEmpty
        var eligibleLove = [Double]()
        for (id, _) in light {
            guard let title = snapshot.titles[id] else { continue }
            let retrieve = pool.count < 2_000 && languageCandidates[title.language, default: 0] < languageLimit
            guard retrieve || needsDecile else {
                if pool.count == 2_000 { break }
                continue
            }
            if retrieve { languageCandidates[title.language, default: 0] += 1 }
            if Task.isCancelled { return [] }
            var features = index.features(title)
            switch ablation {
            case .withoutCommunity: features.values[3] = 0
            case .withoutCraft: features.values[2] = 0; features.values[9] = 0
            case .withoutTiming:
                features.values[7] = 0
                features.values[12] = 0
                features.sequelMoment = 0
            case .withoutLanes: features.values[10] = 0; features.values[11] = 0
            case .withoutLanguage: features.values[4] = 0
            case .withoutRegister:
                features.registerFit = 0
                if features.thread == "Shared emotional register" { features.thread = nil }
            default: break
            }
            guard index.passed(title, features),
                  languageStrength == 0 || index.taste.sampleCount < 5 || features.values[4] >= 0.22 ||
                    features.thread != nil else { continue }
            let aversion = index.aversion(title)
            let personalEligible = !editorial || aversion < FeatureIndex.aversionLimit && index.supportsFormat(title)
            if needsDecile && personalEligible {
                eligibleLove.append(model.loveProbability(features.personalValues))
            }
            guard retrieve, personalEligible || index.supportsFormat(title) &&
                    eventCandidate(title, features: features, index: index) else { continue }
            let fit = features.personal * 0.95 + features.person * 0.85 + features.community * 0.32
            let lightScore = fit + features.values[4] * languageStrength * 0.55 + features.registerFit * 0.24
                + features.values[5] * 0.18 + features.moment * 0.14 - (features.known ? tuning.noveltyPenalty * 0.45 : 0)
                + index.popularityTieBreak(title, weight: popularityWeight)
                + tuning.threadStrength * index.personalThread(features) * (editorial ? 0.65 : 0)
                - 0.4 * aversion * tuning.negativeAffinity
            let era = ablation == .withoutTiming || features.known ? nil : index.periods[id]
            pool.append(Ranked(title: title, features: features, franchises: title.franchiseKeys,
                people: title.diversityPeople, content: ContentSignature(title), personalEligible: personalEligible,
                era: era, score: lightScore + (era == .current ? 0.20 : 0)))
        }
        // Canonical titles must earn their place against the full eligible pool, before retrieval quotas.
        let cutoff = Self.upperDecile(eligibleLove)
        pool.sort { $0.score == $1.score ? $0.title.id < $1.title.id : $0.score > $1.score }
        if editorial {
            // Keep a bounded set of dormant matches for their own shelf.
            // The event lane keeps its independent candidate budget.
            let nostalgia = pool.filter { $0.personalEligible && $0.era == .nostalgia }.prefix(32)
            let personal = pool.filter { $0.personalEligible && $0.era != .nostalgia }.prefix(200 - nostalgia.count)
            let events = pool.filter { !$0.personalEligible }.prefix(max(0, tuning.eventCap * 4))
            pool = Array(personal) + nostalgia + events
        } else {
            pool = Array(pool.prefix(200))
        }
        let loveThreshold = editorial ? 0.16 : 0.24 + 0.24 * min(1, Double(index.taste.sampleCount) / 30)
        for position in pool.indices {
            let f = pool[position].features
            let title = pool[position].title
            let probabilities = model.predict(editorial ? f.personalValues : f.values)
            let score = scoreTitle(title, features: f, index: index, model: model, probabilities: probabilities,
                                   tuning: tuning, ablation: ablation)
            let period = pool[position].era
            pool[position].score = score.value + (score.event ? 0 : period == .current ? 0.24 : period == .nostalgia ? -0.24 : 0)
            pool[position].probabilities = probabilities
            let likelyLoved = probabilities[.highRating, default: 0] >= loveThreshold
            if ablation != .withoutLanes {
                pool[position].lane = score.event ? .event : f.comfort > 0.24 ? .comfort :
                    !likelyLoved && f.thread != nil && !f.known && index.quality(title) >= index.qualityFloor(title) + 0.3 ? .discovery : .love
            }
        }
        pool.removeAll { row in
            if row.lane != .event && !row.personalEligible { return true }
            return index.taste.sampleCount >= 8 && ablation != .withoutLanes &&
                row.lane == .love && (row.probabilities[.highRating, default: 0] < loveThreshold ||
                    row.features.personal < 0.25 && row.features.thread == nil)
        }
        for position in pool.indices {
            let pick = pool[position]
            pool[position].belowFold = !index.passesObviousness(pick.title, features: pick.features,
                love: pick.probabilities[.highRating, default: 0], cutoff: cutoff, tuning: tuning)
        }
        if ablation == .withoutReranking {
            let ordered = pool.sorted { $0.score == $1.score ? $0.title.id < $1.title.id : $0.score > $1.score }
            let personal = ordered.filter { !$0.belowFold }
            let first = personal.prefix(30)
            let firstIDs = Set(first.map { $0.title.id })
            let visible = first.count == 30 ? Array(first) + ordered.filter { !firstIDs.contains($0.title.id) } : personal
            return visible.prefix(limit).map { $0.recommendation(lane: $0.lane, propensity: 1) }
        }
        return rerank(pool, limit: limit, tuning: tuning, index: index, allowExploration: ablation != .withoutLanes, enforcePresentationCaps: enforcePresentationCaps)
    }

    static func upperDecile(_ scores: [Double]) -> Double {
        let descending = scores.sorted(by: >)
        guard !descending.isEmpty else { return .infinity }
        return descending[max(0, Int((Double(descending.count) * 0.10).rounded(.up)) - 1)]
    }

    private func eventCandidate(_ title: Title, features: FeatureVector, index: FeatureIndex) -> Bool {
        let firstRelease = index.snapshot.historical ? title.release : title.digitalRelease ?? title.release
        let recent = firstRelease.map { abs(days(index.now, since: $0)) <= 21 } == true
        return recent && features.moment >= 0.65 && features.event >= 0.30 &&
            (index.trend[title.id, default: 0] > 0.12 || features.event > 0.6)
    }

    struct PersonalScore {
        let fit: Double
        let language: Double
        let moment: Double
        let rest: Double
        let surprise: Double
        let thread: Double
        let aversion: Double

        func value(tuning: Tuning, novelty: Double = 1) -> Double {
            let love = fit + language * tuning.languageStrength
            return love * moment * novelty + rest + max(0, love) * surprise + thread * tuning.threadStrength * novelty
                - aversion * tuning.negativeAffinity
        }
    }

    func personalScore(_ title: Title, features f: FeatureVector, index: FeatureIndex, model: MultiTask,
                       probabilities: [Outcome: Double], tuning: Tuning, ablation: Ablation = .full,
                       legacyPresentation: Bool = false, aversion: Double? = nil) -> PersonalScore {
        let fit = 0.12 + 1.10 * f.personal + 0.58 * f.person + 0.28 * f.community + 0.60 * f.registerFit
        let language = ablation == .withoutLanguage ? 0 : 0.64 * f.values[4]
        let timing = legacyPresentation ? f.moment : f.moment - f.sequelMoment
        let policyConfidence = 0.31 + 0.69 * index.satisfactionEvidence / (index.satisfactionEvidence + 24)
        let learned = ablation == .withoutHeavy ? 0 : model.value(probabilities) * policyConfidence
        let popularity = index.popularityTieBreak(title, weight: ablation == .withoutPopularity ? 0 : tuning.popularityWeight)
        let votes = index.snapshot.historical && title.marketObservedAt.map({ $0 <= index.now }) != true ? 0 : max(0, title.votes)
        let uncertainty = timing > 0.30 ? 0.09 / sqrt(1 + Double(votes) / 70) : 0
        let behavior = ablation == .withoutTiming ? 0 : index.taste.behavior.fit(title)
        let surprise = index.taste.behavior.surprise(for: title) * 0.3
        let rest = learned + f.comfort * 0.32 + f.values[5] * 0.20 + popularity + f.values[12] + uncertainty + behavior
        return PersonalScore(fit: fit, language: language, moment: 1 + timing * 0.19,
                             rest: rest, surprise: surprise, thread: index.editorial == nil ? 0 : index.personalThread(f),
                             aversion: aversion ?? index.aversion(title))
    }

    func scoreTitle(_ title: Title, features f: FeatureVector, index: FeatureIndex, model: MultiTask,
                    probabilities: [Outcome: Double], tuning: Tuning, ablation: Ablation = .full,
                    legacyPresentation: Bool = false, aversion: Double? = nil) -> (value: Double, event: Bool) {
        let legacy = legacyPresentation || index.editorial == nil
        let personal = personalScore(title, features: f, index: index, model: model, probabilities: probabilities,
                                     tuning: tuning, ablation: ablation, legacyPresentation: legacy, aversion: aversion)
        let novelty = f.known ? max(0.1, 1 - tuning.noveltyPenalty) : 1
        let fatigue = Double(min(6, index.taste.items[title.id]?.shown ?? 0)) * 0.08
        let obvious = title.sharedUniverse != nil ? 0.28 : title.franchise != nil ? 0.12 : 0
        let event = (index.editorial == nil || ablation != .withoutLanes) && eventCandidate(title, features: f, index: index) &&
            (personal.aversion >= FeatureIndex.aversionLimit || probabilities[.highRating, default: 0] < 0.58)
        let sequelTiming = legacy ? 0 : f.sequelMoment * 0.19
        let score = personal.value(tuning: tuning, novelty: novelty) - fatigue - obvious
            + (personal.fit + personal.language * tuning.languageStrength) * sequelTiming * novelty
        return (event ? score + f.event * f.moment * 0.24 : score, event)
    }

    private struct Ranked {
        let title: Title
        let features: FeatureVector
        let franchises: [String]
        let people: Set<String>
        let content: ContentSignature
        let personalEligible: Bool
        let era: TastePeriod?
        var score: Double
        var probabilities: [Outcome: Double] = [:]
        var lane: Lane = .love
        var belowFold = false

        func recommendation(lane: Lane, propensity: Double) -> Recommendation {
            Recommendation(title: title, lane: lane, score: score, probabilities: probabilities,
                           cluster: features.cluster, thread: features.thread, known: features.known, propensity: propensity,
                           era: lane == .event ? nil : era)
        }
    }

    private func rerank(_ initial: [Ranked], limit: Int, tuning: Tuning, index: FeatureIndex, allowExploration: Bool, enforcePresentationCaps: Bool) -> [Recommendation] {
        var pool = initial
        var result = [Recommendation]()
        var franchises = [String: Int]()
        var personCounts = [String: Int]()
        var clusterCounts = [String: Int]()
        var languageCounts = [String: Int]()
        let maxLanguage = index.taste.languages.values.max() ?? 0
        let languageMass = index.taste.languages.mapValues { maxLanguage > 0 ? sqrt($0 / maxLanguage) : 0 }
        var eventSlots = 0
        var comfortSlots = 0
        var nostalgiaSlots = 0
        var wildcardSlots = 0
        let quota = Int((Double(min(20, limit)) * tuning.exploration).rounded(.up))
        var generator = RandomSequence(seed: UInt64(max(1, index.now.timeIntervalSince1970)))
        let exploration = ThompsonStats(events: index.snapshot.events, now: index.now)
        var overlap = [TitleID: Double]()
        while result.count < limit && !pool.isEmpty {
            let ranked = pool.indices.compactMap { position -> (index: Int, value: Double)? in
                let item = pool[position]
                if item.belowFold && result.count < 30 { return nil }
                if enforcePresentationCaps &&
                    (item.franchises.contains(where: { franchises[$0, default: 0] >= 2 }) ||
                     item.people.contains(where: { personCounts[$0, default: 0] >= 2 })) { return nil }
                if item.lane == .event && eventSlots >= max(0, tuning.eventCap * (index.editorial == nil ? max(1, limit / 20) : 1)) { return nil }
                if enforcePresentationCaps && item.lane == .comfort && comfortSlots >= max(0, tuning.comfortCap * max(1, limit / 20)) { return nil }
                if enforcePresentationCaps && item.era == .nostalgia && nostalgiaSlots >= 2 && result.count < 20 { return nil }
                if enforcePresentationCaps && item.lane == .discovery && wildcardSlots >= quota { return nil }
                let clusterDecay = log1p(Double(clusterCounts[item.features.cluster, default: 0]))
                let personDecay = item.people.map { log1p(Double(personCounts[$0, default: 0])) }.max() ?? 0
                let mmr = overlap[item.title.id, default: 0]
                let languageCount = Double(languageCounts[item.title.language, default: 0])
                let languageDecay = languageMass.isEmpty ? 0 : log1p(languageCount / (0.24 + languageMass[item.title.language, default: 0]))
                return (position, item.score - tuning.diversityDecay * (clusterDecay + 0.60 * personDecay + 0.80 * mmr + 1.8 * languageDecay))
            }.sorted { $0.value == $1.value ? pool[$0.index].title.id < pool[$1.index].title.id : $0.value > $1.value }
            let threaded = if index.editorial != nil && result.count < 3 {
                ranked.filter { choice in
                    let pick = pool[choice.index]
                    return pick.lane != .event && !pick.features.known &&
                        pick.features.repeatedCredit && pick.features.thread != nil && index.personalThread(pick.features) >= 0.14
                }
            } else { [] as [(index: Int, value: Double)] }
            let ordinary = result.count < 3 ? ranked.filter { pool[$0.index].era != .nostalgia } : ranked
            let freshThreads = threaded.filter { pool[$0.index].era != .nostalgia }
            let choices = !freshThreads.isEmpty ? freshThreads : !ordinary.isEmpty ? ordinary : ranked
            guard let best = choices.first else { break }
            let wildcards = choices.filter { ranked in
                let item = pool[ranked.index]
                return item.features.thread != nil && !item.features.known && index.quality(item.title) >= index.qualityFloor(item.title) + 0.3
                    && item.lane != .event
            }.prefix(12)
            let discoveryDraw = exploration.draw(Lane.discovery.rawValue, using: &generator)
            let needsLane = result.count == min(limit, 20) - 1 && Set(result.map(\.lane)).count == 1
            let alternate = needsLane ? choices.first { pool[$0.index].lane != result.first?.lane } : nil
            let reserveDiscovery = needsLane && alternate == nil && result.first?.lane != .discovery
            let probability = allowExploration && wildcardSlots < quota && result.count >= 2 && !wildcards.isEmpty
                ? (reserveDiscovery ? 1 : bounded(tuning.exploration * (0.6 + 1.2 * discoveryDraw), 0.3)) : 0
            let explore = alternate == nil && Double.random(in: 0..<1, using: &generator) < probability
            let weighted = wildcards.map { candidate -> (Int, Double) in
                let item = pool[candidate.index]
                return (candidate.index, exp(min(3, (candidate.value - best.value) * 2 + 0.3 * (1 - item.features.personal))))
            }
            let sum = weighted.reduce(0.0) { $0 + $1.1 }
            var chosen = alternate?.index ?? best.index
            if explore {
                var pick = Double.random(in: 0..<sum, using: &generator)
                for (position, weight) in weighted {
                    pick -= weight
                    if pick <= 0 { chosen = position; break }
                }
            }
            let wildProbability = weighted.first { $0.0 == chosen }.map { $0.1 / sum } ?? 0
            let propensity = alternate == nil ? (chosen == best.index ? 1 - probability : 0) + probability * wildProbability : 1
            let item = pool.remove(at: chosen)
            let lane: Lane = explore ? .discovery : item.lane
            if lane == .event { eventSlots += 1 }
            if lane == .discovery { wildcardSlots += 1 }
            if lane == .comfort { comfortSlots += 1 }
            if item.era == .nostalgia { nostalgiaSlots += 1 }
            for franchise in item.franchises { franchises[franchise, default: 0] += 1 }
            for person in item.people { personCounts[person, default: 0] += 1 }
            clusterCounts[item.features.cluster, default: 0] += 1
            languageCounts[item.title.language, default: 0] += 1
            for candidate in pool {
                overlap[candidate.title.id] = max(overlap[candidate.title.id, default: 0],
                                                  item.content.similarity(to: candidate.content))
            }
            result.append(item.recommendation(lane: lane, propensity: propensity))
        }
        return result
    }
}
