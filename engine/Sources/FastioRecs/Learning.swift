import Foundation

struct TrainingSample {
    var features: [Double]
    var labels: [Outcome: Double]
    var satisfaction: Double?
    var date: Date
    var weight: Double
    var rating: Event?
}

struct MultiTask {
    private struct Head {
        var coefficients: [Double]
        var interceptCorrection = 0.0
        var logitScale = 1.0

        func logit(_ features: [Double]) -> Double { zip(features, coefficients).reduce(0) { $0 + $1.0 * $1.1 } }
        func predict(_ features: [Double]) -> Double { sigmoid(logit(features) * logitScale + interceptCorrection) }
    }

    private var heads: [Outcome: Head]
    private var weights: [Outcome: Double]
    private var ratingHeads: [(threshold: Double, head: Head)] = []

    func predict(_ features: [Double]) -> [Outcome: Double] {
        heads.mapValues { $0.predict(features) }
    }

    func loveProbability(_ features: [Double]) -> Double {
        heads[.highRating]?.predict(features) ?? 0
    }

    func ratedProbability(_ features: [Double], minimum: Double) -> Double {
        guard !ratingHeads.isEmpty else { return loveProbability(features) }
        let qualifying = ratingHeads.prefix { $0.threshold < minimum }
        let head = ratingHeads.dropFirst(qualifying.count).first?.head
        return min(head?.predict(features) ?? 0, qualifying.map { $0.head.predict(features) }.min() ?? 1)
    }

    func value(_ probabilities: [Outcome: Double]) -> Double {
        Outcome.allCases.reduce(0) { $0 + weights[$1, default: 0] * probabilities[$1, default: 0] }
    }

    static func fit(_ snapshot: Snapshot, now: Date, tuning: Tuning, usePropensity: Bool = true,
                    ratedCalibration: Bool = true, legacyPresentation: Bool = false) -> Self {
        let samples = buildSamples(snapshot, now: now, tuning: tuning, usePropensity: usePropensity,
                                   legacyPresentation: legacyPresentation)
        let split = Int(Double(samples.count) * 0.8)
        let training = Array(samples.prefix(split))
        let calibration = Array(samples.dropFirst(split))
        var heads = [Outcome: Head]()
        var ratingHeads: [(threshold: Double, head: Head)] = []
        for outcome in Outcome.allCases {
            let initial = prior(outcome)
            var head = Head(coefficients: initial)
            let examples = training.compactMap { sample in sample.labels[outcome].map { (sample.features, $0, sample.weight) } }
            if examples.count >= 8 {
                let totalWeight = examples.reduce(0.0) { $0 + $1.2 }
                for _ in 0..<28 {
                    var gradient = Array(repeating: 0.0, count: FeatureVector.count)
                    for (features, label, weight) in examples {
                        let difference = (label - sigmoid(head.logit(features))) * weight
                        for index in gradient.indices { gradient[index] += difference * features[index] }
                    }
                    for index in gradient.indices {
                        let regularization = 0.12 * (head.coefficients[index] - initial[index])
                        head.coefficients[index] += 0.55 * (gradient[index] / totalWeight - regularization)
                    }
                }
            }
            let heldOut = calibration.compactMap { sample in sample.labels[outcome].map { (head.logit(sample.features), $0, sample.weight) } }
            if heldOut.count >= 8 && Set(heldOut.map(\.1)).count > 1 {
                let totalWeight = heldOut.reduce(0.0) { $0 + $1.2 }
                for _ in 0..<32 {
                    var bias = 0.0
                    var scale = 0.0
                    for (logit, label, weight) in heldOut {
                        let difference = (label - sigmoid(head.logitScale * logit + head.interceptCorrection)) * weight
                        bias += difference
                        scale += difference * logit
                    }
                    head.interceptCorrection += 0.20 * (bias / totalWeight - 0.25 * head.interceptCorrection)
                    head.logitScale += 0.12 * (scale / totalWeight - 0.40 * (head.logitScale - 1))
                    head.logitScale = min(1.75, max(0.25, head.logitScale))
                }
            }
            if outcome == .highRating && ratedCalibration {
                let observations = Dictionary(samples.compactMap { sample -> (TitleID, (Event, Double))? in
                    sample.rating.map { ($0.title, ($0, head.logit(sample.features))) }
                }, uniquingKeysWith: { a, b in
                    (a.0.date, a.0.key) < (b.0.date, b.0.key) ? b : a
                })
                let ordered = observations.sorted { $0.key < $1.key }.map(\.value)
                let ratings = ordered.map { $0.0.value }.sorted()
                if ratings.count >= 8 {
                    let profileThreshold = MetricV2Replay.upperQuartile(ratings)
                    // Fit the ordinal thresholds together from the training ratings. An
                    // evaluator can then score any cut point without refitting on test labels.
                    let thresholds = Set(ratings + (1...10).map { Double($0) / 2 }).sorted()
                    let raw = head
                    ratingHeads = thresholds.map { threshold in
                        let rated = ordered.map { ($0.1, $0.0.value >= threshold ? 1.0 : 0.0) }
                        return (threshold, calibrateLoved(raw, rated: rated))
                    }
                    if ratings[0] < profileThreshold,
                       let calibrated = ratingHeads.first(where: { $0.threshold >= profileThreshold }) {
                        head = calibrated.head
                    }
                }
            }
            heads[outcome] = head
        }
        var model = Self(heads: heads, weights: [.details: 0, .start: 0.04, .finish: 0.78,
                                                .highRating: 0.72, .rewatch: 0.24, .abandon: -1.6, .notInterested: -2.2],
                         ratingHeads: ratingHeads)
        model.fitValue(training)
        return model
    }

    private static func calibrateLoved(_ original: Head, rated: [(Double, Double)]) -> Head {
        var head = original
        let center = mean(rated.map(\.0))
        let rate = (rated.reduce(0.0) { $0 + $1.1 } + 0.5) / (Double(rated.count) + 1)
        // Jeffreys smoothing keeps an unobserved class possible. A modest slope prior
        // avoids extreme probabilities when only a few films distinguish adjacent ratings.
        let prior = log(rate / (1 - rate))
        var intercept = prior
        var slope = 0.12
        for _ in 0..<20 {
            var bias = 0.0
            var variance = 0.0
            var gradient = 0.0
            for (logit, label) in rated {
                let residual = label - sigmoid(intercept + slope * (logit - center))
                bias += residual
                variance += (logit - center) * residual
                let prediction = label - residual
                gradient += prediction * (1 - prediction)
            }
            intercept += (bias - (intercept - prior)) / max(1, gradient + 1)
            slope = min(1.25, max(0.035, slope + 0.16 * (variance / Double(rated.count) - 0.75 * (slope - 0.12))))
        }
        head.logitScale = slope
        head.interceptCorrection = intercept - slope * center
        return head
    }

    private mutating func fitValue(_ samples: [TrainingSample]) {
        let prior = weights
        let observed = samples.compactMap { sample in sample.satisfaction.map { (predict(sample.features), $0, sample.weight) } }
        guard observed.count >= 10 else { return }
        // Use only outcomes with an observed satisfaction label. Details clicks have a fixed zero value.
        let ordered = observed.sorted { $0.1 > $1.1 }
        let positives = ordered.prefix(64)
        let negatives = ordered.suffix(64).reversed()
        for _ in 0..<12 {
            for (good, bad) in zip(positives, negatives) where good.1 > bad.1 {
                let step = 0.025 * (1 - sigmoid(value(good.0) - value(bad.0))) * (good.1 - bad.1) * min(2, sqrt(good.2 * bad.2))
                for outcome in Outcome.allCases where outcome != .details {
                    let current = weights[outcome, default: 0]
                    let next = current + step * (good.0[outcome, default: 0] - bad.0[outcome, default: 0])
                        - 0.015 * (current - prior[outcome, default: 0])
                    let range: ClosedRange<Double>
                    switch outcome {
                    case .details: range = 0...0
                    case .start: range = 0...0.05
                    case .finish, .highRating: range = 0.6...1
                    case .rewatch: range = 0.06...0.35
                    case .abandon: range = -2.5 ... -1.5
                    case .notInterested: range = -3.5 ... -2.1
                    }
                    weights[outcome] = min(range.upperBound, max(range.lowerBound, next))
                }
            }
        }
    }

    private static func prior(_ outcome: Outcome) -> [Double] {
        let bias: Double
        let direction: Double
        switch outcome {
        case .details: (bias, direction) = (-2.1, 0.75)
        case .start: (bias, direction) = (-2.0, 0.85)
        case .finish: (bias, direction) = (-2.2, 1.2)
        case .highRating: (bias, direction) = (-1.7, 1.1)
        case .rewatch: (bias, direction) = (-3.2, 0.85)
        case .abandon: (bias, direction) = (-2.45, -0.9)
        case .notInterested: (bias, direction) = (-4.2, -0.65)
        }
        return [bias] + [0.9, 0.42, 0.48, 0.18, 0.45, 0.06, 0.12, -0.10, 1.15, 0.46, -0.14, 0.48].map { $0 * direction }
    }

    static func weight(_ propensity: Double?) -> Double {
        guard let propensity, propensity.isFinite, propensity > 0 else { return 1 }
        return min(8, 1 / min(1, propensity))
    }

    private static func buildSamples(_ snapshot: Snapshot, now: Date, tuning: Tuning, usePropensity: Bool,
                                     legacyPresentation: Bool) -> [TrainingSample] {
        let history = snapshot.events.filter { $0.date < now }
        let observed = PlaybackLearning.effective(history, usualBedtime: PlaybackLearning.bedtime(history))
        let explicit = Dictionary(grouping: observed.filter { $0.impression != nil }) {
            "\($0.title):\($0.impression ?? "")"
        }.values.compactMap { events -> [Event]? in
            guard let impression = events.filter({ $0.signal == .impression }).min(by: { $0.date < $1.date }) else { return nil }
            return events.filter { $0.date >= impression.date && days($0.date, since: impression.date) <= 2 }.sorted { $0.date == $1.date ? $0.key < $1.key : $0.date < $1.date }
        }
        let linkedKeys = Set(explicit.flatMap { $0.map(\.key) })
        let implicit = Dictionary(grouping: observed.filter {
            !linkedKeys.contains($0.key) && [.rating, .finish, .like, .abandon, .rewatch, .progress, .notInterested].contains($0.signal)
        }, by: \.title).values.map { $0.sorted { $0.date < $1.date } }
        let units = (explicit + implicit).filter { unit in
            // Give impression-linked watches an attribution window before using them as negatives.
            guard let first = unit.first else { return false }
            return first.impression == nil || days(now, since: first.date) >= 2
        }.sorted {
            guard let left = $0.first, let right = $1.first else { return false }
            return left.date == right.date ? left.key < right.key : left.date < right.date
        }.suffix(600)
        guard let firstDate = units.first?.first?.date else { return [] }
        let interval = max(1, now.timeIntervalSince(firstDate) / 12)
        var currentBucket = -1
        var featureIndex: FeatureIndex?
        var result = [TrainingSample]()
        for unit in units {
            guard let first = unit.first, let title = snapshot.titles[first.title] else { continue }
            let bucket = Int(first.date.timeIntervalSince(firstDate) / interval)
            if bucket != currentBucket {
                currentBucket = bucket
                let cutoff = firstDate.addingTimeInterval(Double(bucket) * interval - 0.001)
                featureIndex = FeatureIndex(snapshot, now: cutoff, tuning: tuning, groupMarket: false)
            }
            guard let featureIndex else { continue }
            let labels = outcomes(unit, highRating: featureIndex.taste.highRating)
            guard !labels.isEmpty else { continue }
            let satisfaction: Double?
            if labels[.notInterested] == 1 || labels[.abandon] == 1 { satisfaction = -1 }
            else if labels[.finish] == 1 { satisfaction = labels[.highRating] == 1 ? 2 : 1 }
            else if labels[.highRating] == 1 { satisfaction = 1.5 }
            else if first.impression != nil && labels[.finish] != nil { satisfaction = 0 }
            else { satisfaction = nil }
            let probability = unit.first(where: { $0.signal == .impression })?.propensity
            let weight = usePropensity ? Self.weight(probability) : 1
            let rating = unit.last {
                $0.signal == .rating && $0.value.isFinite && (0.5...5).contains($0.value)
            }
            let features = featureIndex.features(title)
            result.append(TrainingSample(features: legacyPresentation ? features.values : features.personalValues, labels: labels,
                                         satisfaction: satisfaction, date: first.date, weight: weight, rating: rating))
        }
        return result
    }

    static func outcomes(_ events: [Event], highRating: Double) -> [Outcome: Double] {
        let linked = events.contains { $0.signal == .impression }
        let ended = events.contains { $0.signal == .sessionEnd }
        let interrupted = ended && PlaybackLearning.classify(events) == .interrupted
        let deferred = events.contains { $0.signal == .notNow }
        let finished = events.contains { $0.signal == .finish || $0.signal == .rewatch || $0.signal == .progress && $0.value >= 0.9 }
        let starts = finished || events.contains { [.start, .progress, .abandon].contains($0.signal) }
        let abandon = !finished && events.contains { $0.signal == .abandon }
        let rating = events.last { $0.signal == .rating }
        var labels = [Outcome: Double]()
        if linked || events.contains(where: { $0.signal == .details }) { labels[.details] = events.contains { $0.signal == .details } ? 1 : 0 }
        if linked || starts { labels[.start] = starts ? 1 : 0 }
        if finished || abandon || linked && !interrupted && !deferred { labels[.finish] = finished ? 1 : 0 }
        if !interrupted && (finished || abandon || linked && !deferred) { labels[.abandon] = abandon ? 1 : 0 }
        if linked || events.contains(where: { $0.signal == .notInterested }) {
            labels[.notInterested] = events.contains { $0.signal == .notInterested && $0.value > 0 } ? 1 : 0
        }
        if events.contains(where: { [.like, .rewatch].contains($0.signal) && $0.value > 0 }) { labels[.highRating] = 1 }
        else if let rating { labels[.highRating] = rating.value >= highRating ? 1 : 0 }
        else if abandon { labels[.highRating] = 0 }
        if finished || linked && !interrupted && !deferred {
            let episodes = Set(events.filter { $0.signal == .finish && $0.episode != nil }.map { "\($0.season ?? 0):\($0.episode ?? 0)" })
            labels[.rewatch] = events.contains { $0.signal == .rewatch } || episodes.count >= 3 ? 1 : 0
        }
        return labels
    }
}

func sigmoid(_ value: Double) -> Double { 1 / (1 + exp(-max(-40, min(40, value)))) }

struct RandomSequence: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9e3779b97f4a7c15
        var value = state
        value = (value ^ (value >> 30)) &* 0xbf58476d1ce4e5b9
        value = (value ^ (value >> 27)) &* 0x94d049bb133111eb
        return value ^ (value >> 31)
    }
}

struct ThompsonStats {
    let settled: [String: (success: Double, failure: Double)]

    init(events: [Event], now: Date) {
        let relevant = events.filter { $0.date <= now }
        let effective = PlaybackLearning.effective(relevant, usualBedtime: PlaybackLearning.bedtime(relevant))
        let attributed = Dictionary(grouping: effective.filter {
            $0.impression != nil && (0...60).contains(days(now, since: $0.date))
        }) { "\($0.title):\($0.impression ?? "")" }
        var settled = [String: (success: Double, failure: Double)]()
        for events in attributed.values {
            guard let first = events.first(where: { $0.signal == .impression }),
                  days(now, since: first.date) >= 2, !events.contains(where: { $0.signal == .notNow }),
                  PlaybackLearning.classify(events) != .interrupted else { continue }
            let keys = [first.row, first.lane?.rawValue].compactMap { $0 }
            let finish = events.contains { $0.signal == .finish }
            let regret = events.contains { $0.signal == .abandon || $0.signal == .notInterested }
            let weight = MultiTask.weight(first.propensity)
            for key in Set(keys) {
                settled[key, default: (0, 0)].success += finish && !regret ? weight : 0
                settled[key, default: (0, 0)].failure += regret ? 3 * weight : finish ? 0 : weight
            }
        }
        self.settled = settled
    }

    func draw(_ key: String, using generator: inout RandomSequence) -> Double {
        let counts = settled[key, default: (0, 0)]
        func gamma(_ shape: Int) -> Double {
            (0..<shape).reduce(0) { value, _ in value - log(Double.random(in: 0.000_001...1, using: &generator)) }
        }
        let alpha = gamma(1 + Int(min(60, counts.success).rounded()))
        let beta = gamma(2 + Int(min(60, counts.failure).rounded()))
        return alpha / (alpha + beta)
    }
}
