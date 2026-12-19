import Foundation

public struct SatisfactionEstimate: Codable, Sendable {
    public let mean: Double
    public let lower: Double
    public let upper: Double
    var halfWidth: Double { (upper - lower) / 2 }

    init(_ values: [Double]) {
        mean = FastioRecs.mean(values)
        guard values.count > 1 else { lower = mean; upper = mean; return }
        var random = RandomSequence(seed: 20261209)
        let means = (0..<2_000).map { _ in
            FastioRecs.mean(values.indices.map { _ in values[Int.random(in: values.indices, using: &random)] })
        }.sorted()
        lower = means[49]
        upper = means[1949]
    }

    init(observed: Double, replicates: [Double], coverage: Double) {
        mean = observed
        let sorted = replicates.sorted()
        guard !sorted.isEmpty else { lower = observed; upper = observed; return }
        let tail = (1 - coverage) / 2
        lower = sorted[Int(Double(sorted.count - 1) * tail)]
        upper = sorted[Int(Double(sorted.count - 1) * (1 - tail))]
    }

}

public struct SatisfactionMetrics: Codable, Sendable {
    public let satisfactionAt20: Double
    public let newReleaseAt20: Double?
    public let recallAt20: Double
    public let ndcgAt20: Double
    public let regretRate: Double?
    public let observedPicks: Int
    public let meanQuality: Double?
    public let novelty: Double
    public let diversity: Double
    public let clusters: Int
    public let qualityViolations: Int
    public let maxPerson: Int
    public let maxFranchise: Int
    public let lanes: Int
    public let laneHits: [String: Int]
    public let finishCalibration: Calibration
    public let loveCalibration: Calibration
    public let firstGoodPickSeconds: Double?
    public let recommendationIDs: [TitleID]
}

public struct SatisfactionFold: Codable, Sendable {
    public let cutoff: Date
    public let end: Date
    public let trainingEvents: Int
    public let positiveOutcomes: Int
    public let lovedOutcomes: Int
    public let regretOutcomes: Int
    public let newReleaseOutcomes: Int
    public let releasedPositives: Int
    public let releasedNewReleases: Int
    public let model: SatisfactionMetrics
    public let baselines: [String: SatisfactionMetrics]
    public let floors: [String]
}

public struct SatisfactionTrial: Codable, Sendable {
    public let round: Int
    public let change: String
    public let tuning: Tuning
    public let satisfaction: SatisfactionEstimate
    public let newRelease: SatisfactionEstimate?
    public let objective: SatisfactionEstimate
    public let pairedGain: SatisfactionEstimate
    public let accepted: Bool
    public let floors: [String]
}

public struct SatisfactionTuning: Codable, Sendable {
    public let chosen: Tuning
    public let development: [SatisfactionFold]
    public let heldOutCutoff: Date?
    public let trials: [SatisfactionTrial]
    public let ablations: [String: SatisfactionEstimate]
    public let roundsWithoutGain: Int
}

struct SatisfactionLabel {
    let gain: Double
    let finish: Double?
    let loved: Double?
    let isNew: Bool
}

struct SatisfactionWindow {
    let cutoff: Date
    let end: Date
    let events: [Event]
    let labels: [TitleID: SatisfactionLabel]
}

extension Recommender {
    static func discountedGain(_ gains: [Double]) -> Double {
        gains.prefix(20).enumerated().reduce(0) { $0 + $1.element / log2(Double($1.offset + 2)) }
    }

    static func satisfaction(_ gains: [Double], ideal: [Double]) -> Double? {
        let maximum = discountedGain(ideal.filter { $0 > 0 }.sorted(by: >))
        return maximum > 0 ? discountedGain(gains) / maximum : nil
    }

    func satisfactionWindows(_ snapshot: Snapshot, now: Date, onlyHeldOut: Bool = false) -> [SatisfactionWindow] {
        let raw = snapshot.events.filter { $0.date < now }
        guard let first = raw.map(\.date).min() else { return [] }
        let effective = PlaybackLearning.effective(raw, usualBedtime: PlaybackLearning.bedtime(raw)).sorted {
            ($0.date, $0.key) < ($1.date, $1.key)
        }
        let interval = 30.0 * 86_400
        var windows = [SatisfactionWindow]()
        let steps = onlyHeldOut ? Array(0..<12) : Array((0..<12).reversed())
        for step in steps {
            let end = now.addingTimeInterval(-Double(step) * interval)
            let cutoff = end.addingTimeInterval(-interval)
            guard cutoff > first else { continue }
            let training = raw.filter { $0.date < cutoff }
            let historical = Dictionary(grouping: training, by: \.title)
            let ratings = historical.values.compactMap { events in
                events.filter { $0.signal == .rating }.max { ($0.date, $0.key) < ($1.date, $1.key) }?.value
            }.sorted()
            let upper = ratings.isEmpty ? 4 : ratings[Int(Double(ratings.count - 1) * 0.75)]
            let lower = ratings.isEmpty ? 2.5 : ratings[Int(Double(ratings.count - 1) * 0.25)]
            let eligible = effective.filter {
                $0.date >= cutoff && $0.date < end &&
                    !($0.source == .letterboxd && $0.signal == .rating && $0.key.hasSuffix(":current:rating"))
            }
            let outcomes = Dictionary(grouping: eligible, by: \.title)
            var labels = [TitleID: SatisfactionLabel]()
            for (id, events) in outcomes {
                guard let title = snapshot.titles[id] else { continue }
                let prior = historical[id] ?? []
                guard !prior.contains(where: {
                    [.start, .finish, .rating, .rewatch, .alreadySeen].contains($0.signal) ||
                        $0.signal == .progress && $0.value >= 0.2
                }) else { continue }
                let rating = events.last { $0.signal == .rating }
                let binge = Set(events.filter {
                    $0.episode != nil && ($0.signal == .finish || $0.signal == .progress && $0.value >= 0.9)
                }.map { "\($0.season ?? 0):\($0.episode ?? 0)" }).count >= 2
                let positive = events.first {
                    [.finish, .alreadySeen, .rewatch].contains($0.signal) || $0.signal == .progress && $0.value >= 0.9
                }
                let loved = (rating.map { $0.value >= upper && $0.value > lower } ?? false) || binge ||
                    events.contains {
                        $0.value > 0 && ($0.signal == .rewatch ||
                            $0.signal == .like && ($0.source != .letterboxd || positive != nil || rating != nil))
                    }
                let earlyExit = events.last { $0.signal == .abandon && $0.value < 0.2 }
                let regret = rating.map { $0.value <= lower } == true ||
                    earlyExit.map { abandon in
                        !events.contains { $0.date >= abandon.date && ($0.signal == .finish || $0.signal == .progress && $0.value >= 0.2) }
                    } == true
                let completed = positive != nil || rating != nil
                guard completed || loved || regret else { continue }
                let watch = positive?.date ?? rating?.date ?? events.first?.date ?? end
                let isNew = title.release.map { (0...90).contains(days(watch, since: $0)) } ?? false
                let gain: Double = regret && !loved ? -2 : loved ? 3 : 1
                labels[id] = SatisfactionLabel(gain: gain, finish: completed ? 1 : regret ? 0 : nil,
                    loved: loved ? 1 : rating != nil || regret ? 0 : nil, isNew: isNew)
            }
            if labels.values.contains(where: { $0.gain > 0 }) {
                windows.append(SatisfactionWindow(cutoff: cutoff, end: end, events: training, labels: labels))
                if onlyHeldOut { break }
            }
        }
        return windows
    }

    func forecastSnapshot(_ snapshot: Snapshot, in window: SatisfactionWindow) -> Snapshot {
        var asOf = Snapshot(titles: snapshot.titles, events: window.events,
            communities: snapshot.communities.filter { $0.observed.map { $0 < window.cutoff } == true },
            trends: snapshot.trends.filter { $0.date < window.cutoff },
            music: snapshot.music.filter { $0.lastPlayed.map { $0 < window.cutoff } == true })
        asOf.historical = true
        return asOf
    }

    private func forecastMetrics(_ rows: [Recommendation], window: SatisfactionWindow, index: FeatureIndex,
                                 finish: Calibration, love: Calibration) -> SatisfactionMetrics {
        let rows = Array(rows.prefix(20))
        let gains = rows.map { window.labels[$0.title.id]?.gain ?? 0 }
        let newGains = rows.map { window.labels[$0.title.id].flatMap { $0.isNew ? $0.gain : nil } ?? 0 }
        let ideal = window.labels.values.map(\.gain)
        let positive = ideal.filter { $0 > 0 }.count
        let hits = gains.filter { $0 > 0 }.count
        let observed = gains.filter { $0 != 0 }.count
        let signatures = rows.map { ContentSignature($0.title) }
        var pairs = 0
        var distance = 0.0
        for i in signatures.indices {
            for j in 0..<i {
                pairs += 1
                distance += 1 - bounded(signatures[i].similarity(to: signatures[j]))
            }
        }
        var laneHits = Dictionary(uniqueKeysWithValues: Lane.allCases.map { ($0.rawValue, 0) })
        var people = [String: Int]()
        var franchises = [String: Int]()
        for (pick, gain) in zip(rows, gains) {
            if gain > 0 { laneHits[pick.lane.rawValue, default: 0] += 1 }
            for person in pick.title.diversityPeople { people[person, default: 0] += 1 }
            for franchise in pick.title.franchiseKeys { franchises[franchise, default: 0] += 1 }
        }
        let good = gains.firstIndex { $0 > 0 }
        // Simulated sequential browsing: two seconds per visible card, censor sessions with no good pick.
        let firstGood = good.map { Double($0 + 1) * 2 }
        return SatisfactionMetrics(satisfactionAt20: Self.satisfaction(gains, ideal: ideal) ?? 0,
            newReleaseAt20: Self.satisfaction(newGains, ideal: window.labels.values.filter(\.isNew).map(\.gain)),
            recallAt20: Double(hits) / Double(max(1, positive)),
            ndcgAt20: Self.satisfaction(gains.map { $0 > 0 ? 1 : 0 }, ideal: ideal.map { $0 > 0 ? 1 : 0 }) ?? 0,
            regretRate: observed > 0 ? Double(gains.filter { $0 < 0 }.count) / Double(observed) : nil,
            observedPicks: observed, meanQuality: rows.isEmpty ? nil : mean(rows.map { index.quality($0.title) }),
            novelty: Double(rows.filter { !$0.known }.count) / Double(max(1, rows.count)),
            diversity: pairs > 0 ? distance / Double(pairs) : 0, clusters: Set(rows.map(\.cluster)).count,
            qualityViolations: rows.filter { !index.passed($0.title, index.features($0.title)) }.count,
            maxPerson: people.values.max() ?? 0, maxFranchise: franchises.values.max() ?? 0,
            lanes: Set(rows.map(\.lane)).count, laneHits: laneHits, finishCalibration: finish,
            loveCalibration: love, firstGoodPickSeconds: firstGood, recommendationIDs: rows.map { $0.title.id })
    }

    func contentBaseline(_ index: FeatureIndex) -> [Recommendation] {
        var ranked = [Recommendation]()
        for title in index.snapshot.titles.values where eligible(title, in: index, allowUpcoming: false, allowRepeat: false) {
            autoreleasepool {
                let features = index.features(title)
                guard index.passed(title, features) else { return }
                let position = ranked.firstIndex { row in
                    row.score < features.personal || row.score == features.personal && row.title.id > title.id
                } ?? ranked.endIndex
                guard position < 20 else { return }
                ranked.insert(Recommendation(title: title, lane: .love, score: features.personal, probabilities: [:],
                    cluster: features.cluster, thread: nil, known: features.known, propensity: 1), at: position)
                if ranked.count > 20 { ranked.removeLast() }
            }
        }
        return ranked
    }

    func forecast(_ snapshot: Snapshot, window: SatisfactionWindow, tuning: Tuning,
                          baseline: [Recommendation], ablation: Ablation = .full, diagnostics: Bool = false, editorial: Bool = true) -> SatisfactionFold {
        let training = forecastSnapshot(snapshot, in: window)
        let index = FeatureIndex(training, now: window.cutoff, tuning: tuning, editorial: editorial)
        let model = MultiTask.fit(training, now: window.cutoff, tuning: tuning,
                                  usePropensity: ablation != .withoutPropensity, ratedCalibration: editorial, legacyPresentation: !editorial)
        let rows = rank(training, now: window.cutoff, tuning: tuning, limit: 20, allowRepeat: false,
                        ablation: ablation, fitted: model, editorial: editorial, prepared: index)
        let released = window.labels.filter { id, _ in
            snapshot.titles[id]?.release.map { $0 <= window.cutoff } == true
        }
        let observations = released.sorted { $0.key < $1.key }.compactMap { id, label -> ([Outcome: Double], SatisfactionLabel)? in
            guard let title = snapshot.titles[id] else { return nil }
            let features = index.features(title)
            return (model.predict(editorial ? features.personalValues : features.values), label)
        }
        let finish = Calibration(observations.compactMap { prediction, outcome in
            outcome.finish.map { (prediction[.finish, default: 0], $0) }
        })
        let love = Calibration(observations.compactMap { prediction, outcome in
            outcome.loved.map { (prediction[.highRating, default: 0], $0) }
        })
        let metrics = forecastMetrics(rows, window: window, index: index, finish: finish, love: love)
        let content = forecastMetrics(baseline, window: window, index: index, finish: Calibration([]), love: Calibration([]))
        var baselines = ["contentOnly": content]
        if diagnostics {
            // Historical popularity and similar snapshots are unavailable. These two diagnostic comparators
            // use today's provider order over titles already released, and are never used for tuning.
            let ordered = snapshot.titles.values.filter { eligible($0, in: index, allowUpcoming: false, allowRepeat: false) }
            let popularity = ordered.sorted { $0.popularity == $1.popularity ? $0.id < $1.id : $0.popularity > $1.popularity }.prefix(20)
            let seed = index.taste.lastFinished?.id
            let similar = snapshot.communities.filter { $0.source == .tmdbSimilar && $0.anchor == seed }
                .max { ($0.observed ?? .distantPast) < ($1.observed ?? .distantPast) }
            let allowed = Set(ordered.map(\.id))
            let similarTitles = (similar?.titles ?? []).filter(allowed.contains).prefix(20).compactMap { snapshot.titles[$0] }
            func evaluate(_ titles: some Sequence<Title>) -> SatisfactionMetrics {
                let picks = titles.map { title in
                    let f = index.features(title)
                    return Recommendation(title: title, lane: .love, score: 0, probabilities: [:], cluster: f.cluster,
                                          thread: nil, known: f.known, propensity: 1)
                }
                return forecastMetrics(picks, window: window, index: index, finish: Calibration([]), love: Calibration([]))
            }
            baselines["popularityRetrospective"] = evaluate(popularity)
            baselines["tmdbSimilarRetrospective"] = evaluate(similarTitles)
        }
        var failures = [String]()
        if finish.failsFloor { failures.append("finishECE") }
        if metrics.novelty < 0.60 { failures.append("novelty") }
        if metrics.diversity + 1e-9 < content.diversity { failures.append("diversity") }
        if metrics.qualityViolations > 0 { failures.append("quality") }
        if metrics.maxPerson > 2 { failures.append("personCap") }
        if metrics.maxFranchise > 2 { failures.append("franchiseCap") }
        let multipleLanes = index.taste.items.values.contains { $0.comfort > 0.25 && $0.title.lightRegister } ||
            !index.taste.eventAffinity.isEmpty || rows.contains { $0.thread != nil && !$0.known }
        if multipleLanes && metrics.lanes < 2 { failures.append("lanes") }
        if rows.count < 20 && baseline.count >= 20 { failures.append("top20Coverage") }
        return SatisfactionFold(cutoff: window.cutoff, end: window.end, trainingEvents: window.events.count,
            positiveOutcomes: window.labels.values.filter { $0.gain > 0 }.count,
            lovedOutcomes: window.labels.values.filter { $0.gain == 3 }.count,
            regretOutcomes: window.labels.values.filter { $0.gain < 0 }.count,
            newReleaseOutcomes: window.labels.values.filter { $0.isNew && $0.gain > 0 }.count,
            releasedPositives: released.values.filter { $0.gain > 0 }.count,
            releasedNewReleases: released.values.filter { $0.isNew && $0.gain > 0 }.count,
            model: metrics, baselines: baselines, floors: failures)
    }

    public func satisfactionDevelopment(_ snapshot: Snapshot, tuning: Tuning, now: Date) -> [SatisfactionFold] {
        satisfactionWindows(snapshot, now: now).dropLast().map { window in
            let historical = forecastSnapshot(snapshot, in: window)
            return forecast(snapshot, window: window, tuning: tuning,
                baseline: contentBaseline(FeatureIndex(historical, now: window.cutoff, tuning: Tuning())), diagnostics: true)
        }
    }

    public func satisfactionHeldOut(_ snapshot: Snapshot, tuning: Tuning, now: Date) -> SatisfactionFold? {
        guard let window = satisfactionWindows(snapshot, now: now, onlyHeldOut: true).last else { return nil }
        let historical = forecastSnapshot(snapshot, in: window)
        return forecast(snapshot, window: window, tuning: tuning,
            baseline: contentBaseline(FeatureIndex(historical, now: window.cutoff, tuning: Tuning())), diagnostics: true)
    }

    public func satisfactionTuning(_ snapshot: Snapshot, from current: Tuning = Tuning(), now: Date) -> SatisfactionTuning {
        let result = metricV2Tuning(snapshot, from: current, now: now)
        let trials = result.trials.compactMap { trial -> SatisfactionTrial? in
            guard let gain = trial.pairedGain, let objective = trial.objective else { return nil }
            return SatisfactionTrial(round: trial.round, change: trial.change, tuning: trial.tuning,
                satisfaction: trial.satisfaction ?? SatisfactionEstimate([]),
                newRelease: trial.newRelease, objective: objective, pairedGain: gain,
                accepted: trial.accepted, floors: trial.floors)
        }
        func timeEstimate(_ folds: [SatisfactionFold]) -> SatisfactionEstimate {
            let newCount = folds.count { $0.model.newReleaseAt20 != nil }
            let scale = newCount > 0 ? Double(folds.count) / Double(newCount) : 0
            return SatisfactionEstimate(folds.map {
                $0.model.satisfactionAt20 + 0.5 * scale * ($0.model.newReleaseAt20 ?? 0)
            })
        }
        var diagnostics = ["full": timeEstimate(result.development)]
        for ablation in Ablation.allCases where ablation != .full && !Task.isCancelled {
            let windows = satisfactionWindows(snapshot, now: now).dropLast()
            let folds = windows.prefix(result.development.count).map { window in
                autoreleasepool {
                    let historical = forecastSnapshot(snapshot, in: window)
                    let baseline = contentBaseline(FeatureIndex(historical, now: window.cutoff, tuning: Tuning(), editorial: false))
                    return forecast(snapshot, window: window, tuning: result.chosen, baseline: baseline, ablation: ablation)
                }
            }
            diagnostics[ablation.rawValue] = timeEstimate(folds)
        }
        return SatisfactionTuning(chosen: result.chosen, development: result.development,
            heldOutCutoff: result.heldOutCutoff, trials: trials, ablations: diagnostics,
            roundsWithoutGain: result.roundsWithoutGain)
    }
}
