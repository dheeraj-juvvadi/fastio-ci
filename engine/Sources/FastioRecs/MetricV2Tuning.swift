import Foundation

extension Recommender {
    public func metricV2(_ snapshot: Snapshot, tuning: Tuning, now: Date) -> MetricV2Comparison {
        let replay = MetricV2Replay(snapshot, now: now)
        let bootstrap = MetricV2Bootstrap(replay: replay)
        let run = replay.evaluate([tuning])[0]
        return Self.comparison(run, baselines: Self.metricBaselines(replay), bootstrap: bootstrap)
    }

    public func metricV2Tuning(_ snapshot: Snapshot, from current: Tuning = Tuning(), now: Date,
                               timeSnapshot: Snapshot? = nil) -> MetricV2Tuning {
        let temporal = timeSnapshot ?? snapshot.timeReplay
        let windows = satisfactionWindows(temporal, now: now)
        let heldOut = windows.last?.cutoff
        let development = Array(windows.dropLast())
        let replay = MetricV2Replay(snapshot, now: heldOut ?? now)
        let bootstrap = MetricV2Bootstrap(replay: replay)
        let contentRows = development.map { window in
            autoreleasepool {
                contentBaseline(FeatureIndex(forecastSnapshot(temporal, in: window), now: window.cutoff,
                                             tuning: Tuning(), editorial: false))
            }
        }
        func forecasts(_ tuning: Tuning, editorial: Bool = true, diagnostics: Bool = false) -> [SatisfactionFold] {
            development.indices.map { i in
                autoreleasepool {
                    forecast(temporal, window: development[i], tuning: tuning, baseline: contentRows[i],
                             diagnostics: diagnostics, editorial: editorial)
                }
            }
        }

        let baselines = Self.metricBaselines(replay)
        let contentPoints = bootstrap.points(baselines[0].run)
        let roundTwoWindows = forecasts(Tuning(), editorial: false)
        let incumbentWindows = forecasts(current)
        let grid = windows.count >= 4 ? Self.metricGrid(current) : []
        let candidates = grid.filter { $0 != current }
        let evaluated = replay.evaluate([current] + candidates)
        let incumbent = evaluated[0]
        let incumbentPoints = bootstrap.points(incumbent)
        let incumbentObjective = incumbentPoints.first?.objective(versus: contentPoints[0])

        var trials = zip(candidates, evaluated.dropFirst()).map { tuning, run in
            let points = bootstrap.points(run)
            let love = Calibration(run.calibration)
            let estimate = MetricV2Bootstrap.estimate(zip(points, contentPoints).map { $0.objective(versus: $1) })
            return GridTrial(tuning: tuning, objective: estimate,
                gain: bootstrap.gains(points, versus: incumbentPoints, normalizedAgainst: contentPoints),
                love: love, floors: love.failsFloor ? ["loveECE"] : [])
        }
        func checkGuardrails(_ position: Int, strict: Bool = false) {
            let time = forecasts(trials[position].tuning)
            trials[position].time = time
            trials[position].floors += Self.guardrailFailures(time, improvingOn: incumbentWindows, original: roundTwoWindows)
            if strict {
                trials[position].floors += Self.lowerGuardrails(time, comparedWith: incumbentWindows)
            }
        }

        var winner: Int?
        var decision = "retained-current"
        for i in trials.indices where trials[i].gain?.lower ?? 0 > 0 && trials[i].floors.isEmpty && !Task.isCancelled {
            checkGuardrails(i)
            guard trials[i].floors.isEmpty else { continue }
            if let previous = winner {
                let a = bootstrap.points(evaluated[i + 1]), b = bootstrap.points(evaluated[previous + 1])
                let separation = bootstrap.gains(a, versus: b, normalizedAgainst: contentPoints)
                if separation?.lower ?? 0 > 0 ||
                    (separation?.upper ?? 0) >= 0 && Self.simpler(trials[i].tuning, than: trials[previous].tuning) {
                    winner = i
                }
            } else {
                winner = i
            }
        }
        if winner != nil {
            decision = "paired-bootstrap"
        } else if !Task.isCancelled, let best = trials.indices.filter({ trials[$0].objective != nil }).max(by: { a, b in
            let lhs = trials[a].objective?.mean ?? -.infinity, rhs = trials[b].objective?.mean ?? -.infinity
            return lhs == rhs ? Self.simpler(trials[b].tuning, than: trials[a].tuning) : lhs < rhs
        }), let objective = trials[best].objective, let incumbentObjective, objective.mean > incumbentObjective,
           let ece = trials[best].love.ece, ece <= 0.08 {
            if trials[best].time == nil {
                checkGuardrails(best, strict: true)
            } else if let time = trials[best].time {
                trials[best].floors += Self.lowerGuardrails(time, comparedWith: incumbentWindows)
            }
            if trials[best].floors.isEmpty {
                winner = best
                decision = "point-estimate"
            }
        }

        var records = trials.enumerated().map { i, trial in trial.record(accepted: i == winner) }
        if grid.contains(current) {
            let love = Calibration(incumbent.calibration)
            let trial = GridTrial(tuning: current,
                objective: MetricV2Bootstrap.estimate(zip(incumbentPoints, contentPoints).map { $0.objective(versus: $1) }),
                gain: bootstrap.gains(incumbentPoints, versus: incumbentPoints, normalizedAgainst: contentPoints),
                love: love, time: incumbentWindows,
                floors: Self.guardrailFailures(incumbentWindows, improvingOn: incumbentWindows, original: roundTwoWindows) +
                    (love.failsFloor ? ["loveECE"] : []))
            records.append(trial.record(accepted: false))
        }
        let best = winner.map { trials[$0] }
        let chosen = best?.tuning ?? current
        let selectedWindows = best?.time ?? incumbentWindows
        let comparison = Self.comparison(winner.map { evaluated[$0 + 1] } ?? incumbent, baselines: baselines, bootstrap: bootstrap)
        return MetricV2Tuning(chosen: chosen, comparison: comparison, trials: records,
            roundsWithoutGain: decision == "paired-bootstrap" || grid.isEmpty ? 0 : 1,
            development: Task.isCancelled ? selectedWindows : forecasts(chosen, diagnostics: true),
            finishCalibration: Calibration(combining: selectedWindows.map(\.model.finishCalibration)),
            heldOutCutoff: heldOut, selectionDecision: grid.isEmpty ? "insufficient-windows" : decision)
    }

    private struct GridTrial {
        let tuning: Tuning
        let objective: SatisfactionEstimate?
        let gain: SatisfactionEstimate?
        let love: Calibration
        var time: [SatisfactionFold]?
        var floors: [String]

        func record(accepted: Bool) -> MetricV2Trial {
            let name = "negativeAffinity=\(tuning.negativeAffinity), threadStrength=\(tuning.threadStrength), " +
                "language=\(tuning.languageStrength), halfLifeDays=\(tuning.halfLifeDays)"
            let new = time?.compactMap(\.model.newReleaseAt20) ?? []
            return MetricV2Trial(round: 1, change: name, tuning: tuning, objective: objective, pairedGain: gain,
                satisfaction: time.map { SatisfactionEstimate($0.map(\.model.satisfactionAt20)) },
                newRelease: new.isEmpty ? nil : SatisfactionEstimate(new), loveCalibration: love,
                accepted: accepted, floors: Array(Set(floors)).sorted())
        }
    }

    private typealias MetricBaseline = (name: String, run: MetricV2Replay.Run)

    private static func metricBaselines(_ replay: MetricV2Replay) -> [MetricBaseline] {
        let original = replay.evaluate([Tuning()], roundTwo: true, baselines: true)
        let roundThree = replay.evaluate([Tuning()], roundThree: true)[0]
        return [("contentOnly", original[1]), ("popularity", original[2]), ("round2", original[0]), ("round3", roundThree)]
    }

    private static func comparison(_ run: MetricV2Replay.Run, baselines: [MetricBaseline],
                                   bootstrap: MetricV2Bootstrap) -> MetricV2Comparison {
        let points = bootstrap.points(run)
        let modelPoints = baselines.map { bootstrap.points($0.run) }
        let content = modelPoints[0]
        return MetricV2Comparison(model: bootstrap.scores(run, points: points, against: content),
            baselines: Dictionary(uniqueKeysWithValues: baselines.indices.map {
                (baselines[$0].name, bootstrap.scores(baselines[$0].run, points: modelPoints[$0], against: content))
            }),
            pairedGains: Dictionary(uniqueKeysWithValues: baselines.indices.compactMap { i in
                bootstrap.gains(points, versus: modelPoints[i], normalizedAgainst: content).map { (baselines[i].name, $0) }
            }))
    }

    static func guardrailFailures(_ trial: [SatisfactionFold], improvingOn incumbent: [SatisfactionFold],
                                  original: [SatisfactionFold]) -> [String] {
        var failures = Set(trial.flatMap(\.floors))
        let finish = Calibration(combining: trial.map(\.model.finishCalibration))
        if finish.failsFloor { failures.insert("finishECE") }
        for reference in [incumbent, original] {
            let delta = zip(trial, reference).map { $0.model.satisfactionAt20 - $1.model.satisfactionAt20 }
            if SatisfactionEstimate(delta).upper < -1e-9 { failures.insert("timeS20") }
            if SatisfactionEstimate(newReleaseDifferences(trial, reference)).upper < -1e-9 {
                failures.insert("newReleaseS20")
            }
        }
        return failures.sorted()
    }

    private static func lowerGuardrails(_ trial: [SatisfactionFold], comparedWith incumbent: [SatisfactionFold]) -> [String] {
        let delta = zip(trial, incumbent).map { $0.model.satisfactionAt20 - $1.model.satisfactionAt20 }
        var failures = [String]()
        if mean(delta) < -1e-9 { failures.append("timeS20") }
        if mean(newReleaseDifferences(trial, incumbent)) < -1e-9 { failures.append("newReleaseS20") }
        return failures
    }

    private static func newReleaseDifferences(_ trial: [SatisfactionFold], _ reference: [SatisfactionFold]) -> [Double] {
        zip(trial, reference).compactMap { a, b in
            guard let left = a.model.newReleaseAt20, let right = b.model.newReleaseAt20 else { return nil }
            return left - right
        }
    }

    static func metricGrid(_ current: Tuning) -> [Tuning] {
        var choices = [Tuning]()
        for halfLife in [365.0, 540] {
            for language in [0.95, 1.35] {
                for thread in [1.0, 1.25, 1.6] {
                    for negative in [0.5, 1.0, 1.5] {
                        var trial = current
                        trial.halfLifeDays = halfLife
                        trial.languageStrength = language
                        trial.threadStrength = thread
                        trial.negativeAffinity = negative
                        choices.append(trial)
                    }
                }
            }
        }
        return choices
    }

    private static func simpler(_ left: Tuning, than right: Tuning) -> Bool {
        (left.threadStrength, left.languageStrength, abs(left.negativeAffinity - 1), left.halfLifeDays) <
            (right.threadStrength, right.languageStrength, abs(right.negativeAffinity - 1), right.halfLifeDays)
    }
}
