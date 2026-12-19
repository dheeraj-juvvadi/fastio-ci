import Foundation

public struct ReliabilityBin: Codable, Sendable {
    public let lower: Double
    public let upper: Double
    public let samples: Int
    public let predicted: Double?
    public let observed: Double?
}

public struct Calibration: Codable, Sendable {
    public let ece: Double?
    public let samples: Int
    public let positives: Int
    public let bins: [ReliabilityBin]

    var failsFloor: Bool {
        samples >= 30 && positives > 0 && positives < samples && (ece ?? 1) > 0.08
    }

    init(combining slices: [Calibration]) {
        samples = slices.reduce(0) { $0 + $1.samples }
        positives = slices.reduce(0) { $0 + $1.positives }
        bins = (0..<10).map { index in
            let values = slices.map { $0.bins[index] }
            let count = values.reduce(0) { $0 + $1.samples }
            let prediction = values.reduce(0.0) { $0 + Double($1.samples) * ($1.predicted ?? 0) }
            let observed = values.reduce(0.0) { $0 + Double($1.samples) * ($1.observed ?? 0) }
            return ReliabilityBin(lower: Double(index) / 10, upper: Double(index + 1) / 10, samples: count,
                                  predicted: count > 0 ? prediction / Double(count) : nil,
                                  observed: count > 0 ? observed / Double(count) : nil)
        }
        ece = samples > 0 ? bins.reduce(0) {
            $0 + Double($1.samples) * abs(($1.predicted ?? 0) - ($1.observed ?? 0))
        } / Double(samples) : nil
    }

    init(_ observations: [(Double, Double)]) {
        let group = Dictionary(grouping: observations) { min(9, Int(bounded($0.0) * 10)) }
        bins = (0..<10).map { index in
            let values = group[index] ?? []
            return ReliabilityBin(lower: Double(index) / 10, upper: Double(index + 1) / 10, samples: values.count,
                                  predicted: values.isEmpty ? nil : mean(values.map(\.0)),
                                  observed: values.isEmpty ? nil : mean(values.map(\.1)))
        }
        samples = observations.count
        positives = observations.filter { $0.1 > 0.5 }.count
        if observations.isEmpty { ece = nil }
        else {
            ece = bins.reduce(0) { total, bin in
                total + Double(bin.samples) * abs((bin.predicted ?? 0) - (bin.observed ?? 0))
            } / Double(observations.count)
        }
    }
}

public struct BacktestMetrics: Codable, Sendable {
    public let recommendations: Int
    public let hits: Int
    public let recallAt20: Double
    public let ndcgAt20: Double
    public let diversity: Int
    public let novelty: Double
    public let regretRate: Double?
    public let regretObservations: Int
    public let averageQuality: Double?
    public let finishCalibration: Calibration
    public let highRatingCalibration: Calibration
    public let laneHits: [String: Int]
    public let clusterHits: [String: Int]
}

public struct BacktestReport: Codable, Sendable {
    public let cutoff: Date?
    public let trainingEvents: Int
    public let eligibleDistinctPositives: Int
    public let holdout: [TitleID]
    public let holdoutNames: [String]
    public let availableHoldout: Int
    public let candidateCount: Int
    public let model: BacktestMetrics
    public let baselines: [String: BacktestMetrics]
    public let ablations: [String: BacktestMetrics]
    public let strictlyBeatsBaselines: Bool
}

public struct RetentionMetrics: Codable, Sendable {
    public let suggestionSessions: Int
    public let satisfyingSessions: Int
    public let suggestionStartAndFinishRate: Double?
    public let satisfyingDaysPerWeek: Double?
    public let firstGoodPickSeconds: Double?
    public let rowPlayThrough: [String: Double]

    public init(events: [Event], until: Date = .now) {
        let events = events.filter { (0...28).contains(days(until, since: $0.date)) }
        let attributable = Dictionary(grouping: events.filter { $0.impression != nil }) {
            "\($0.profile):\($0.title):\($0.impression ?? "")"
        }
        var impressions = [(Event, started: Bool, finished: Bool)]()
        var rows = [String: (shown: Int, started: Int, finished: Int)]()
        for outcomes in attributable.values {
            guard let first = outcomes.filter({ $0.signal == .impression }).min(by: { $0.date < $1.date }),
                  first.session != nil else { continue }
            let window = outcomes.filter { $0.date >= first.date && days($0.date, since: first.date) <= 2 }
            let started = window.contains { $0.signal == .start }
            let finished = started && window.contains { $0.signal == .finish }
            impressions.append((first, started, finished))
            if let row = first.row {
                rows[row, default: (0, 0, 0)].shown += 1
                if started { rows[row, default: (0, 0, 0)].started += 1 }
                if finished { rows[row, default: (0, 0, 0)].finished += 1 }
            }
        }
        let exposures = Dictionary(grouping: impressions) { "\($0.0.profile):\($0.0.session ?? "")" }
        let successful = exposures.filter { $0.value.contains { $0.finished } }
        suggestionSessions = exposures.count
        satisfyingSessions = successful.count
        suggestionStartAndFinishRate = exposures.isEmpty ? nil : Double(successful.count) / Double(exposures.count)
        let dates = successful.values.compactMap { $0.first(where: { $0.finished })?.0.date }
        let calendar = Calendar.current
        let dayCount = Set(dates.map { calendar.startOfDay(for: $0) }).count
        satisfyingDaysPerWeek = exposures.isEmpty ? nil : Double(dayCount) / 4
        let opens = Dictionary(events.filter { $0.signal == .sessionOpened && $0.session != nil }.map {
            ("\($0.profile):\($0.session ?? "")", $0.date)
        }, uniquingKeysWith: min)
        let times = successful.compactMap { session, values -> Double? in
            guard let origin = opens[session] else { return nil }
            let ids = Set(values.filter(\.finished).compactMap { $0.0.impression })
            return events.filter {
                "\($0.profile):\($0.session ?? "")" == session && $0.signal == .start &&
                    $0.date >= origin && $0.impression.map { ids.contains($0) } == true
            }.map { $0.date.timeIntervalSince(origin) }.min()
        }
        firstGoodPickSeconds = times.isEmpty ? nil : mean(times)
        rowPlayThrough = rows.mapValues { Double($0.finished) / Double(max(1, $0.shown)) }
    }
}

extension Recommender {
    private struct Split {
        let training: Snapshot
        let cutoff: Date
        let labels: [TitleID: Double]
        let after: [TitleID: [Event]]
        let positives: Int
    }

    private struct Scored {
        let title: Title
        let cluster: String
        let lane: Lane
        let probabilities: [Outcome: Double]
    }

    @concurrent public func backtest(_ snapshot: Snapshot, tuning: Tuning = Tuning(),
                                     includeAblations: Bool = true, now: Date = .now) async -> BacktestReport {
        let job = Task(priority: .background) { evaluate(snapshot, tuning: tuning, includeAblations: includeAblations, now: now) }
        return await job.value
    }

    private func split(_ snapshot: Snapshot, now: Date) -> Split? {
        let raw = snapshot.events.filter { $0.date <= now }
        let events = PlaybackLearning.effective(raw, usualBedtime: nil)
        let history = Dictionary(grouping: events, by: \.title)
        let titleRatings = history.values.compactMap { $0.filter { $0.signal == .rating }.max(by: { $0.date < $1.date })?.value }.sorted()
        let high = titleRatings.isEmpty ? 4 : max(4, titleRatings[Int(Double(titleRatings.count - 1) * 0.75)])
        let positives = history.compactMap { id, events -> (TitleID, Date, Double)? in
            let first = events.filter {
                $0.signal == .finish || $0.signal == .rewatch ||
                    $0.signal == .rating && $0.value >= high
            }.map(\.date).min()
            guard let first, snapshot.titles[id] != nil else { return nil }
            let love = events.contains { $0.signal == .rating && $0.value >= high }
            return (id, first, love ? 2 : 1)
        }.sorted { ($0.1, $0.0) < ($1.1, $1.0) }
        guard positives.count >= 5 else { return nil }
        let holdout = positives.suffix(max(1, Int(ceil(Double(positives.count) / 10))))
        guard let first = holdout.first else { return nil }
        let cutoff = first.1.addingTimeInterval(-0.001)
        let labels = Dictionary(uniqueKeysWithValues: holdout.map { ($0.0, $0.2) })
        let training = Snapshot(titles: snapshot.titles, events: raw.filter { $0.date <= cutoff && labels[$0.title] == nil },
            communities: snapshot.communities.filter { $0.observed.map { $0 <= cutoff } ?? true },
            trends: snapshot.trends.filter { $0.date <= cutoff })
        return Split(training: training, cutoff: cutoff, labels: labels,
                     after: Dictionary(grouping: events.filter { $0.date > cutoff && $0.date <= now }, by: \.title),
                     positives: positives.count)
    }

    func evaluate(_ snapshot: Snapshot, tuning: Tuning, includeAblations: Bool, now: Date) -> BacktestReport {
        guard let split = split(snapshot, now: now) else {
            let empty = BacktestMetrics(recommendations: 0, hits: 0, recallAt20: 0, ndcgAt20: 0, diversity: 0, novelty: 0,
                regretRate: nil, regretObservations: 0, averageQuality: nil, finishCalibration: Calibration([]),
                highRatingCalibration: Calibration([]), laneHits: [:], clusterHits: [:])
            return BacktestReport(cutoff: nil, trainingEvents: 0, eligibleDistinctPositives: 0, holdout: [], holdoutNames: [],
                availableHoldout: 0, candidateCount: 0, model: empty, baselines: [:], ablations: [:], strictlyBeatsBaselines: false)
        }
        let index = FeatureIndex(split.training, now: split.cutoff, tuning: tuning)
        let candidates = split.training.titles.values.filter {
            eligible($0, in: index, allowUpcoming: false, allowRepeat: false)
        }.sorted { $0.id < $1.id }
        let candidateIDs = Set(candidates.map(\.id))
        let fitted = MultiTask.fit(split.training, now: split.cutoff, tuning: tuning)
        let full = rank(split.training, now: split.cutoff, tuning: tuning, limit: 20, allowRepeat: false, fitted: fitted)
        let baselineScores: [String: (Title) -> Double] = [
            "popularity": { log1p(max(0, $0.popularity)) },
            "contentOnly": { index.features($0).personal },
            "tmdbSimilar": { title in
                guard let seed = index.taste.lastFinished?.id,
                      let list = split.training.communities.first(where: { $0.source == .tmdbSimilar && $0.anchor == seed }),
                      let position = list.titles.firstIndex(of: title.id) else { return -1 }
                return 1 / Double(position + 1)
            }
        ]
        let modelObservations = split.after.compactMap { id, events -> ([Outcome: Double], [Outcome: Double])? in
            guard candidateIDs.contains(id), let title = snapshot.titles[id] else { return nil }
            let observed = MultiTask.outcomes(events, highRating: index.taste.highRating)
            guard observed[.finish] != nil || observed[.highRating] != nil else { return nil }
            return (fitted.predict(index.features(title).personalValues), observed)
        }
        let fullCalibration = Self.calibration(modelObservations)
        let primary = metrics(full.map(Self.scored), split: split, index: index, calibration: fullCalibration)
        var baselines = [String: BacktestMetrics]()
        for (name, scorer) in baselineScores {
            var ordered = [(title: Title, score: Double)]()
            for title in candidates {
                let score = scorer(title)
                if score >= 0 { ordered.append((title, score)) }
            }
            ordered.sort { $0.score == $1.score ? $0.title.id < $1.title.id : $0.score > $1.score }
            let predictor = baselinePrediction(snapshot: split.training, score: scorer, highRating: index.taste.highRating)
            let validation = ordered.compactMap { title, score -> ([Outcome: Double], [Outcome: Double])? in
                guard let events = split.after[title.id] else { return nil }
                return (predictor(score), MultiTask.outcomes(events, highRating: index.taste.highRating))
            }
            let rows = ordered.prefix(20).map { title, score in
                Scored(title: title, cluster: index.features(title).cluster, lane: .love, probabilities: predictor(score))
            }
            baselines[name] = metrics(rows, split: split, index: index, calibration: Self.calibration(validation))
        }
        var ablations = [String: BacktestMetrics]()
        if includeAblations {
            for ablation in Ablation.legacy {
                let model = ablation == .withoutPropensity ? MultiTask.fit(split.training, now: split.cutoff, tuning: tuning, usePropensity: false) : fitted
                let rows = rank(split.training, now: split.cutoff, tuning: tuning, limit: 20, allowRepeat: false,
                                ablation: ablation, fitted: model)
                let calibration = Self.calibration(rows.compactMap { row in
                    split.after[row.title.id].map { (row.probabilities, MultiTask.outcomes($0, highRating: index.taste.highRating)) }
                })
                ablations[ablation.rawValue] = metrics(rows.map(Self.scored), split: split, index: index, calibration: calibration)
            }
        }
        let holdout = split.labels.keys.sorted()
        let beats = baselines.values.allSatisfy { primary.recallAt20 > $0.recallAt20 && primary.ndcgAt20 > $0.ndcgAt20 }
        return BacktestReport(cutoff: split.cutoff, trainingEvents: split.training.events.count, eligibleDistinctPositives: split.positives,
                              holdout: holdout, holdoutNames: holdout.compactMap { snapshot.titles[$0]?.name },
                              availableHoldout: holdout.filter { candidateIDs.contains($0) }.count, candidateCount: candidates.count,
                              model: primary, baselines: baselines, ablations: ablations, strictlyBeatsBaselines: beats)
    }

    private static func scored(_ row: Recommendation) -> Scored {
        Scored(title: row.title, cluster: row.cluster, lane: row.lane, probabilities: row.probabilities)
    }

    private static func calibration(_ samples: [([Outcome: Double], [Outcome: Double])]) -> (Calibration, Calibration) {
        func head(_ outcome: Outcome) -> Calibration {
            Calibration(samples.compactMap { predictions, labels in
                guard let probability = predictions[outcome], let label = labels[outcome] else { return nil }
                return (probability, label)
            })
        }
        return (head(.finish), head(.highRating))
    }

    private func metrics(_ rows: [Scored], split: Split, index: FeatureIndex,
                         calibration: (Calibration, Calibration)) -> BacktestMetrics {
        var dcg = 0.0
        var hits = 0
        var lanes = Dictionary(uniqueKeysWithValues: Lane.allCases.map { ($0.rawValue, 0) })
        var clusters = [String: Int]()
        var regrets = 0
        var regretObservations = 0
        for (rank, row) in rows.enumerated() {
            if let grade = split.labels[row.title.id] {
                hits += 1
                lanes[row.lane.rawValue, default: 0] += 1
                clusters[row.cluster, default: 0] += 1
                dcg += (exp2(grade) - 1) / log2(Double(rank + 2))
            }
            if let events = split.after[row.title.id], !events.isEmpty {
                let observed = MultiTask.outcomes(events, highRating: index.taste.highRating)
                let rating = events.filter { $0.signal == .rating }.max(by: { $0.date < $1.date })?.value
                if observed[.finish] != nil || observed[.notInterested] != nil || rating != nil {
                    regretObservations += 1
                    if observed[.abandon] == 1 || observed[.notInterested] == 1 ||
                        rating.map({ $0 <= index.taste.ratingMean - 0.75 }) == true { regrets += 1 }
                }
            }
        }
        let ideal = split.labels.values.sorted(by: >).prefix(20).enumerated().reduce(0.0) {
            $0 + (exp2($1.element) - 1) / log2(Double($1.offset + 2))
        }
        return BacktestMetrics(recommendations: rows.count, hits: hits,
            recallAt20: Double(hits) / Double(split.labels.count), ndcgAt20: ideal > 0 ? dcg / ideal : 0,
            diversity: Set(rows.map(\.cluster)).count,
            novelty: Double(rows.filter { !index.features($0.title).known }.count) / Double(max(1, rows.count)),
            regretRate: regretObservations == 0 ? nil : Double(regrets) / Double(regretObservations),
            regretObservations: regretObservations,
            averageQuality: rows.isEmpty ? nil : mean(rows.map { $0.title.quality }),
            finishCalibration: calibration.0, highRatingCalibration: calibration.1, laneHits: lanes, clusterHits: clusters)
    }

    private func baselinePrediction(snapshot: Snapshot, score: (Title) -> Double, highRating: Double) -> (Double) -> [Outcome: Double] {
        let events = Dictionary(grouping: snapshot.events, by: \.title)
        var fitted = [Outcome: [(Double, Double)]]()
        for (id, records) in events {
            guard let title = snapshot.titles[id] else { continue }
            let value = score(title)
            guard value >= 0 else { continue }
            let outcomes = MultiTask.outcomes(records.sorted { $0.date < $1.date }, highRating: highRating)
            for task in [Outcome.finish, .highRating] {
                if let label = outcomes[task] { fitted[task, default: []].append((value, label)) }
            }
        }
        let sorted = fitted.mapValues { $0.sorted { ($0.0, $0.1) < ($1.0, $1.1) } }
        return { value in
            sorted.compactMapValues { samples in
                guard samples.count >= 4 else { return nil }
                let target = samples.sorted { abs($0.0 - value) < abs($1.0 - value) }.prefix(max(5, samples.count / 4))
                let prior = mean(samples.map(\.1))
                return (target.reduce(0) { $0 + $1.1 } + 3 * prior) / (Double(target.count) + 3)
            }
        }
    }

    func tune(_ snapshot: Snapshot, current: Tuning, now: Date) -> Tuning {
        metricV2Tuning(snapshot, from: current, now: now).chosen
    }
}
