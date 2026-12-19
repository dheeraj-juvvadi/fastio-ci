import Foundation

public struct MetricV2Scores: Codable, Sendable {
    public let auc: SatisfactionEstimate?
    public let kendallTau: SatisfactionEstimate?
    public let hr20: SatisfactionEstimate?
    public let hr50: SatisfactionEstimate?
    public let mrr: SatisfactionEstimate?
    public let objective: SatisfactionEstimate?
    public let orderingPairs: Int
    public let ratedTitles: Int
    public let lovedTitles: Int
    public let recoverableLovedTitles: Int
    public let loveCalibration: Calibration?
}

public struct MetricV2Comparison: Codable, Sendable {
    public let model: MetricV2Scores
    public let baselines: [String: MetricV2Scores]
    public let pairedGains: [String: SatisfactionEstimate]
}

public struct MetricV2Trial: Codable, Sendable {
    public let round: Int
    public let change: String
    public let tuning: Tuning
    public let objective: SatisfactionEstimate?
    public let pairedGain: SatisfactionEstimate?
    public let satisfaction: SatisfactionEstimate?
    public let newRelease: SatisfactionEstimate?
    public let loveCalibration: Calibration
    public let accepted: Bool
    public let floors: [String]
}

public struct MetricV2Tuning: Codable, Sendable {
    public let chosen: Tuning
    public let comparison: MetricV2Comparison
    public let trials: [MetricV2Trial]
    public let roundsWithoutGain: Int
    public let development: [SatisfactionFold]
    public let finishCalibration: Calibration
    public let heldOutCutoff: Date?
    public let selectionDecision: String?
}

struct MetricV2Replay {
    struct Rated {
        let id: TitleID
        let stars: Double
    }

    struct Run {
        var rated: [Double]
        var loved: [Int]
        var calibration: [(Double, Double)] = []
    }

    struct Fold {
        let rated: [Rated]
        var ids: Set<TitleID> { Set(rated.map(\.id)) }
    }

    private let snapshot: Snapshot
    private let now: Date
    private let candidates: [TitleID]
    private let calibrationThreshold: Double
    let folds: [Fold]
    let rated: [Rated]
    let loved: [TitleID]
    let ratingFolds: [TitleID: Int]

    init(_ snapshot: Snapshot, now: Date) {
        self.snapshot = snapshot
        self.now = now
        let events = Dictionary(grouping: snapshot.events.filter {
            $0.date < now && snapshot.titles[$0.title] != nil
        }, by: \.title)
        let ratings = events.compactMap { id, events -> Rated? in
            Self.rating(events).map { Rated(id: id, stars: $0) }
        }.sorted { $0.id < $1.id }
        folds = Self.franchiseFolds(ratings, catalogue: snapshot.titles)
        rated = folds.flatMap(\.rated)
        calibrationThreshold = Self.upperQuartile(ratings.map(\.stars).sorted())
        ratingFolds = Dictionary(uniqueKeysWithValues: folds.enumerated().flatMap { fold, group in
            group.rated.map { ($0.id, fold) }
        })
        let stars = events.compactMapValues { events in
            events.filter { $0.signal == .rating && $0.value.isFinite && (0.5...5).contains($0.value) }
                .max { ($0.date, $0.key) < ($1.date, $1.key) }?.value
        }
        let percentile = Self.upperQuartile(stars.values.sorted())
        loved = events.keys.filter { id in
            stars[id].map { $0 >= percentile } == true ||
                events[id]?.contains { [.like, .rewatch].contains($0.signal) && $0.value > 0 } == true
        }.sorted()
        candidates = snapshot.titles.values.lazy.filter { $0.release.map { $0 <= now } ?? ($0.detailed && $0.votes > 25) }
            .map(\.id).sorted()
    }

    static func rating(_ events: [Event]) -> Double? {
        events.lazy.filter {
            $0.signal == .rating && ($0.source == .letterboxd || $0.source == .moctale) &&
                $0.value.isFinite && (0.5...5).contains($0.value)
        }.max { ($0.date, $0.key) < ($1.date, $1.key) }?.value
    }

    static func upperQuartile(_ values: [Double]) -> Double {
        values.isEmpty ? 4 : values[Int(Double(values.count - 1) * 0.75)]
    }

    static func franchiseFolds(_ ratings: [Rated], catalogue: [TitleID: Title]) -> [Fold] {
        var parents = [TitleID: TitleID]()
        func root(_ id: TitleID) -> TitleID {
            var node = id
            while let next = parents[node] { node = next }
            return node
        }
        func join(_ a: TitleID, _ b: TitleID) {
            let left = root(a), right = root(b)
            if left != right { parents[max(left, right)] = min(left, right) }
        }
        var first = [String: TitleID]()
        for title in catalogue.values.sorted(by: { $0.id < $1.id }) {
            for key in title.franchiseKeys {
                if let member = first[key] { join(member, title.id) }
                else { first[key] = title.id }
            }
            if let predecessor = title.predecessor { join(title.id, predecessor) }
        }
        let groups = Dictionary(grouping: ratings) { root($0.id) }
        // Spread large groups first, then balance individual ratings across the folds.
        let ordered = groups.values.sorted {
            if $0.count != $1.count { return $0.count > $1.count }
            let left = mean($0.map(\.stars)), right = mean($1.map(\.stars))
            return left == right ? $0[0].id < $1[0].id : left > right
        }
        var folds = Array(repeating: [Rated](), count: 5)
        var start = 0
        for group in ordered {
            let index = (0..<folds.count).map { (start + $0) % folds.count }
                .min { folds[$0].count < folds[$1].count } ?? 0
            folds[index] += group
            start = (index + 1) % folds.count
        }
        return folds.map { Fold(rated: $0.sorted { $0.id < $1.id }) }
    }

    func training(excluding ids: Set<TitleID>) -> Snapshot {
        var training = snapshot
        training.events.removeAll { $0.date >= now || ids.contains($0.title) }
        return training
    }

    private struct FitKey: Equatable {
        let halfLife: Double
        let shrinkage: Double
        let roles: [Role: Double]
        let market: Bool

        init(_ tuning: Tuning) {
            halfLife = tuning.halfLifeDays
            shrinkage = tuning.shrinkage
            roles = tuning.roleScales
            market = tuning.popularityWeight > 0
        }
    }

    // Stream personal scores over the unseen catalogue. The legacy options replay the published
    // Round 2/3 policies on the exact same holdouts, with their original eligibility and scoring.
    func evaluate(_ settings: [Tuning], roundTwo: Bool = false, roundThree: Bool = false,
                  baselines: Bool = false) -> [Run] {
        let legacyPresentation = roundTwo || roundThree
        guard !settings.isEmpty else { return [] }
        let engine = Recommender()
        var runs = Array(repeating: Run(rated: [], loved: []), count: settings.count + (baselines ? 2 : 0))
        let fits = settings.map(FitKey.init)
        var groups = [[Int]]()
        for position in settings.indices {
            if let i = groups.firstIndex(where: { fits[$0[0]] == fits[position] }) { groups[i].append(position) }
            else { groups.append([position]) }
        }
        for positions in groups where !Task.isCancelled {
            let base = settings[positions[0]]
            let baselineGroup = baselines && positions.contains(0)
            for fold in folds where !fold.rated.isEmpty {
                if Task.isCancelled { return runs }
                let fit = training(excluding: fold.ids)
                let index = FeatureIndex(fit, now: now, tuning: base, editorial: !roundTwo, editorialMarket: false)
                let model = MultiTask.fit(fit, now: now, tuning: base, ratedCalibration: !roundTwo,
                                          legacyPresentation: legacyPresentation)
                for item in fold.rated {
                    guard let title = fit.titles[item.id] else { continue }
                    let features = index.features(title)
                    let values = legacyPresentation ? features.values : features.personalValues
                    let probabilities = model.predict(values)
                    let personal = engine.personalScore(title, features: features, index: index, model: model,
                        probabilities: probabilities, tuning: base, legacyPresentation: legacyPresentation)
                    let predicted = roundTwo ? probabilities[.highRating, default: 0] :
                        model.ratedProbability(values, minimum: calibrationThreshold)
                    for position in positions {
                        let tuning = settings[position]
                        let score = legacyPresentation
                            ? engine.scoreTitle(title, features: features, index: index, model: model,
                                probabilities: probabilities, tuning: tuning, legacyPresentation: true,
                                aversion: personal.aversion).value
                            : personal.value(tuning: tuning)
                        runs[position].rated.append(score)
                        runs[position].calibration.append((predicted, item.stars >= calibrationThreshold ? 1 : 0))
                    }
                    if baselineGroup {
                        runs[settings.count].rated.append(features.personal)
                        runs[settings.count + 1].rated.append(title.popularity)
                    }
                }
            }
            for id in loved {
                if Task.isCancelled { return runs }
                let ranks = autoreleasepool {
                    let fit = training(excluding: [id])
                    let index = FeatureIndex(fit, now: now, tuning: base, editorial: !roundTwo, editorialMarket: false)
                    let model = MultiTask.fit(fit, now: now, tuning: base, ratedCalibration: !roundTwo,
                                          legacyPresentation: legacyPresentation)
                    return recovery(id, index: index, engine: engine, model: model,
                                    settings: positions.map { settings[$0] }, baselines: baselineGroup, legacyPresentation: legacyPresentation)
                }
                for (offset, position) in positions.enumerated() {
                    runs[position].loved.append(ranks[offset])
                }
                if baselineGroup {
                    runs[settings.count].loved.append(ranks[positions.count])
                    runs[settings.count + 1].loved.append(ranks[positions.count + 1])
                }
            }
        }
        return runs
    }

    private func recovery(_ id: TitleID, index: FeatureIndex, engine: Recommender, model: MultiTask,
                          settings: [Tuning], baselines: Bool, legacyPresentation: Bool) -> [Int] {
        let count = settings.count + (baselines ? 2 : 0)
        let missing = Array(repeating: 0, count: count)
        guard let target = index.snapshot.titles[id],
              engine.eligible(target, in: index, allowUpcoming: false, allowRepeat: false) else { return missing }
        let targetFeatures = index.features(target)
        guard !legacyPresentation || index.passed(target, targetFeatures) else { return missing }
        func scores(_ title: Title, _ features: FeatureVector) -> [Double] {
            let probability = model.predict(legacyPresentation ? features.values : features.personalValues)
            let personal = engine.personalScore(title, features: features, index: index, model: model,
                probabilities: probability, tuning: settings[0], legacyPresentation: legacyPresentation)
            var scores = settings.map { tuning in
                guard legacyPresentation else { return personal.value(tuning: tuning) }
                let score = engine.scoreTitle(title, features: features, index: index, model: model,
                    probabilities: probability, tuning: tuning, legacyPresentation: true, aversion: personal.aversion)
                return score.event || personal.aversion < FeatureIndex.aversionLimit ? score.value : -.infinity
            }
            if baselines { scores += [features.personal, title.popularity] }
            return scores
        }
        let targetScores = scores(target, targetFeatures)
        var ranks = targetScores.map { $0.isFinite ? 1 : 0 }
        guard ranks.contains(where: { $0 > 0 }) else { return ranks }
        for candidate in candidates {
            if Task.isCancelled { return missing }
            guard candidate != id, let title = index.snapshot.titles[candidate],
                  engine.eligible(title, in: index, allowUpcoming: false, allowRepeat: false) else { continue }
            autoreleasepool {
                let features = index.features(title)
                guard !legacyPresentation || index.passed(title, features) else { return }
                let values = scores(title, features)
                for i in ranks.indices where targetScores[i].isFinite {
                    if values[i] > targetScores[i] || values[i] == targetScores[i] && title.id < id {
                        ranks[i] += 1
                    }
                }
            }
        }
        return ranks
    }
}

struct MetricV2Bootstrap {
    private struct Pair {
        let a: Int
        let b: Int
        let ratingOrder: Int
        let auc: Bool
    }

    struct Point {
        let auc: Double?
        let tau: Double?
        let hr20: Double?
        let hr50: Double?
        let mrr: Double?

        func objective(versus base: Point) -> Double? {
            guard let auc, let hr50, let mrr, let baselineAUC = base.auc, let baselineMRR = base.mrr else { return nil }
            func normalized(_ value: Double, _ reference: Double) -> Double {
                // Gain as a share of baseline-to-perfect headroom. A perfect bootstrap
                // reference has no headroom, so use the absolute gain for that replicate.
                reference < 1 ? (value - reference) / (1 - reference) : value - reference
            }
            return 0.5 * normalized(auc, baselineAUC) + 0.3 * hr50 + 0.2 * normalized(mrr, baselineMRR)
        }
    }

    private let rated: [Int]
    private let loved: [Int]
    private let pairs: [Pair]
    private let weights: [[Int]]

    init(replay: MetricV2Replay, iterations: Int = 1_200) {
        let ids = Set(replay.rated.map(\.id)).union(replay.loved).sorted()
        let positions = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
        rated = replay.rated.compactMap { positions[$0.id] }
        loved = replay.loved.compactMap { positions[$0] }
        var pairs = [Pair]()
        for (i, a) in replay.rated.enumerated() {
            for j in 0..<i {
                let b = replay.rated[j]
                guard replay.ratingFolds[a.id] == replay.ratingFolds[b.id] else { continue }
                let delta = a.stars - b.stars
                pairs.append(Pair(a: i, b: j, ratingOrder: delta == 0 ? 0 : delta > 0 ? 1 : -1, auc: abs(delta) >= 1))
            }
        }
        self.pairs = pairs
        var random = RandomSequence(seed: 20261209)
        weights = [Array(repeating: 1, count: ids.count)] + (0..<iterations).map { _ in
            var replicate = Array(repeating: 0, count: ids.count)
            for _ in ids { replicate[Int.random(in: ids.indices, using: &random)] += 1 }
            return replicate
        }
    }

    func points(_ run: MetricV2Replay.Run) -> [Point] {
        guard run.rated.count == rated.count, run.loved.count == loved.count else { return [] }
        let orders = pairs.map { pair in
            let left = run.rated[pair.a], right = run.rated[pair.b]
            return left == right ? 0 : left > right ? 1 : -1
        }
        return weights.map { weights in
            var concordant = 0, discordant = 0, onlyScoreTied = 0, onlyRatingTied = 0
            var aucWins = 0.0, aucPairs = 0
            for (pair, scoreOrder) in zip(pairs, orders) {
                let count = weights[rated[pair.a]] * weights[rated[pair.b]]
                let direction = pair.ratingOrder * scoreOrder
                if pair.auc {
                    aucPairs += count
                    aucWins += direction > 0 ? Double(count) : direction == 0 ? Double(count) / 2 : 0
                }
                if direction > 0 { concordant += count }
                else if direction < 0 { discordant += count }
                else if pair.ratingOrder != 0 { onlyScoreTied += count }
                else if scoreOrder != 0 { onlyRatingTied += count }
            }
            let tauDenominator = sqrt(Double(concordant + discordant + onlyScoreTied) *
                                      Double(concordant + discordant + onlyRatingTied))
            var n = 0, hits20 = 0, hits50 = 0, reciprocal = 0.0
            for (position, rank) in zip(loved, run.loved) {
                let count = weights[position]
                n += count
                guard rank > 0 else { continue }
                if rank <= 20 { hits20 += count }
                if rank <= 50 { hits50 += count }
                reciprocal += Double(count) / Double(rank)
            }
            return Point(auc: aucPairs > 0 ? aucWins / Double(aucPairs) : nil,
                tau: tauDenominator > 0 ? Double(concordant - discordant) / tauDenominator : nil,
                hr20: n > 0 ? Double(hits20) / Double(n) : nil,
                hr50: n > 0 ? Double(hits50) / Double(n) : nil, mrr: n > 0 ? reciprocal / Double(n) : nil)
        }
    }

    func scores(_ run: MetricV2Replay.Run, points: [Point], against base: [Point]) -> MetricV2Scores {
        MetricV2Scores(auc: Self.estimate(points.map(\.auc)), kendallTau: Self.estimate(points.map(\.tau)),
            hr20: Self.estimate(points.map(\.hr20)), hr50: Self.estimate(points.map(\.hr50)),
            mrr: Self.estimate(points.map(\.mrr)), objective: Self.estimate(zip(points, base).map { $0.objective(versus: $1) }),
            orderingPairs: pairs.count(where: \.auc), ratedTitles: rated.count, lovedTitles: loved.count,
            recoverableLovedTitles: run.loved.count { $0 > 0 },
            loveCalibration: run.calibration.isEmpty ? nil : Calibration(run.calibration))
    }

    func gains(_ trial: [Point], versus other: [Point], normalizedAgainst base: [Point]) -> SatisfactionEstimate? {
        Self.estimate(zip(zip(trial, other), base).map { pair, base in
            guard let a = pair.0.objective(versus: base), let b = pair.1.objective(versus: base) else { return nil }
            return a - b
        })
    }

    static func estimate(_ samples: [Double?]) -> SatisfactionEstimate? {
        guard let first = samples.first, let observed = first else { return nil }
        return SatisfactionEstimate(observed: observed, replicates: Array(samples.dropFirst().compactMap { $0 }), coverage: 0.90)
    }
}
