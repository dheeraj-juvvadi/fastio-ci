import AppKit
import XCTest
@testable import Fastio

final class PreheatPredictorTests: XCTestCase {
    private let grid: [PreheatTarget] = (0..<20).map { i in
        let box = CGRect(x: (i % 5) * 160, y: (i / 5) * 232, width: 152, height: 224)
        return PreheatTarget(id: "card-\(i)", rect: box)
    }
    private let center = CGPoint(x: 396, y: 576)
    private let viewport = PreheatViewport(size: CGSize(width: 1280, height: 800), scale: 2)
    private let movie = MediaItem(id: "tt-preheat", type: .movie, name: "Offline fixture")

    /// Shared with eval_preheat.py. A 600 ms reach sampled at 60 Hz. Frame 27
    /// is 150 ms before the click. No frame after the cutoff is fed to move().
    @discardableResult
    private func approach(_ predictor: PreheatPredictor, trial: Int = 0, shifted: Bool = false,
                          through: Int = 27, base: TimeInterval = 0,
                          targets: [PreheatTarget]? = nil, scale: Double = 1) -> PreheatPrediction? {
        let angle = Double(trial) * 2.39996323
        let distance = Double(285 + trial % 20 * 11)
        for frame in 0...through {
            let time = Double(frame) / 60
            let u = time / 0.6
            let jerk = u * u * u * (10 + u * (-15 + 6 * u))
            let remaining = (1 - (shifted ? pow(jerk, 1.8) : jerk)) * distance
            let noise = shifted ? 0.60 * sin(.pi * u) : 0
            let phase = Double(frame) * 2.2 + Double(trial) * 0.49
            let x = center.x + cos(angle) * remaining + sin(phase) * noise
            let y = center.y + sin(angle) * remaining + cos(phase) * noise
            predictor.move(to: CGPoint(x: x * scale, y: y * scale), at: base + time, targets: targets ?? grid)
        }
        return predictor.prediction
    }

    func testBallisticSweepsNeverStartAWarm() {
        let predictor = PreheatPredictor()
        for row in 0..<4 {
            for step in 0...120 {
                let x = row.isMultiple(of: 2) ? step * 8 - 80 : 880 - step * 8
                let point = CGPoint(x: x, y: row * 232 + 112)
                XCTAssertNil(predictor.move(to: point, at: Double(row * 2) + Double(step) / 120, targets: grid))
            }
        }
        XCTAssertEqual(predictor.noClickProbability, 1)
        XCTAssertEqual(predictor.stats.cancelledFalseStarts, 0)
    }

    func testHomingFindsExactCenterCardAtLeast150MillisecondsBeforeClick() {
        var correct = 0
        for trial in 0..<100 {
            let prediction = approach(PreheatPredictor(), trial: trial)
            if let prediction, prediction.id == grid[12].id, prediction.startedAt <= 0.450001 { correct += 1 }
        }
        XCTAssertGreaterThan(correct, 90)
    }

    func testBakedWeightsMatchPythonAndIgnorePointScaleAndCandidateOrder() throws {
        let predictor = PreheatPredictor()
        let forecast = try XCTUnwrap(approach(predictor))
        XCTAssertEqual(forecast.confidence, 0.9651214, accuracy: 0.0002)
        XCTAssertEqual(predictor.noClickProbability, 0.0348249, accuracy: 0.0002)
        XCTAssertEqual(forecast.startedAt, 23.0 / 60, accuracy: 0.00001)
        let scaled = grid.reversed().map {
            PreheatTarget(id: $0.id, rect: $0.rect.applying(CGAffineTransform(scaleX: 2, y: 2)))
        }
        let other = try XCTUnwrap(approach(PreheatPredictor(), targets: scaled, scale: 2))
        XCTAssertEqual(other.id, forecast.id)
        XCTAssertEqual(other.confidence, forecast.confidence, accuracy: 0.0001)
    }

    func testSingleBrakingSpikeNeedsConfirmationAndReversalCancels() {
        let predictor = PreheatPredictor()
        XCTAssertNil(approach(predictor, through: 22))
        predictor.reset()
        XCTAssertNotNil(approach(predictor, base: 1))
        let veered = CGPoint(x: 414.5, y: 613)
        XCTAssertNil(predictor.move(to: veered, at: 1 + 28.0 / 60, targets: grid))
        XCTAssertEqual(predictor.stats.cancelledFalseStarts, 1)
    }

    func testAmbiguousTwinsAndMissingGeometryProduceNoClick() {
        let twins = [grid[12], PreheatTarget(id: "twin", rect: grid[12].rect)]
        XCTAssertNil(approach(PreheatPredictor(), targets: twins))
        XCTAssertNil(approach(PreheatPredictor(), targets: []))
        XCTAssertNil(approach(PreheatPredictor(), targets: [.init(id: "empty", rect: .zero)]))
        let predictor = PreheatPredictor()
        XCTAssertNotNil(approach(predictor))
        XCTAssertNil(predictor.move(to: center, at: 0.47, targets: []))
        XCTAssertNil(predictor.prediction)
    }

    func testScrollAndMomentumClearTheRingAndRestartTheFullQuietPeriod() throws {
        let predictor = PreheatPredictor()
        XCTAssertNotNil(approach(predictor))
        predictor.scroll(at: 0.5)
        XCTAssertNil(predictor.prediction)
        for gesture in 1...50 {
            let t = 0.5 + Double(gesture) * 0.125
            predictor.scroll(at: t)
            for i in 0...12 {
                let point = CGPoint(x: 396 + (12 - i) * (12 - i), y: 576)
                XCTAssertNil(predictor.move(to: point, at: t + Double(i) / 100, targets: grid))
            }
        }
        XCTAssertTrue(predictor.isSuppressed(at: 6.99999))
        XCTAssertFalse(predictor.isSuppressed(at: 7))
        XCTAssertNil(predictor.move(to: center, at: 7, targets: grid))
        XCTAssertEqual(predictor.stats.cancelledFalseStarts, 1)
        XCTAssertEqual(predictor.adaptationNorm, 0)
        XCTAssertEqual(try XCTUnwrap(approach(predictor, base: 8)).id, grid[12].id)
    }

    func testStationaryInvalidLateAndOutOfOrderSamples() {
        let predictor = PreheatPredictor()
        for n in 0..<32 {
            XCTAssertNil(predictor.move(to: center, at: Double(n) / 120, targets: grid))
        }
        let first = approach(predictor, base: 1)
        XCTAssertNotNil(first)
        XCTAssertEqual(predictor.move(to: .zero, at: 1.1, targets: grid), first)
        XCTAssertNil(predictor.move(to: center, at: 2, targets: grid))
        XCTAssertNotNil(approach(predictor, base: 3))
        XCTAssertNil(predictor.move(to: CGPoint(x: CGFloat.nan, y: 0), at: 3.48, targets: grid))
        XCTAssertNil(predictor.prediction)
    }

    func testClickUsesAdmissionTimeOnceAndCountsWrongTarget() throws {
        let predictor = PreheatPredictor()
        let prediction = try XCTUnwrap(approach(predictor, through: 33))
        predictor.recordClick(at: center, targets: grid, time: 0.60)
        XCTAssertEqual(predictor.stats.hits, 1)
        XCTAssertEqual(predictor.stats.averageLeadMs, 1000 * (0.6 - prediction.startedAt), accuracy: 0.001)
        XCTAssertGreaterThan(predictor.adaptationNorm, 0)
        XCTAssertNil(predictor.prediction)
        predictor.recordClick(at: center, targets: grid, time: 0.61)
        XCTAssertEqual(predictor.stats.hits, 1)
        XCTAssertNotNil(approach(predictor, base: 1))
        predictor.recordClick(at: CGPoint(x: 76, y: 112), targets: grid, time: 1.60)
        XCTAssertEqual(predictor.stats.misses, 1)
        XCTAssertEqual(predictor.stats.accuracy, 0.5)
    }

    func testNegativeFeedbackRequiresMatchingIDAndIsBounded() throws {
        let predictor = PreheatPredictor()
        let first = try XCTUnwrap(approach(predictor))
        predictor.recordMiss(predictedID: "different")
        XCTAssertEqual(predictor.prediction, first)
        XCTAssertEqual(predictor.adaptationNorm, 0)
        predictor.recordMiss(predictedID: first.id)
        predictor.recordMiss(predictedID: first.id)
        XCTAssertEqual(predictor.stats.cancelledFalseStarts, 1)
        XCTAssertEqual(predictor.stats.misses, 1)
        XCTAssertGreaterThan(predictor.adaptationNorm, 0)
        for i in 1...250 {
            if let next = approach(predictor, trial: i, base: Double(i)) {
                predictor.recordMiss(predictedID: next.id)
            }
            XCTAssertLessThanOrEqual(predictor.adaptationNorm, 0.541)
        }
        XCTAssertEqual(PreheatPredictor().adaptationNorm, 0, "Adaptation must not leak between windows")
    }

    func testFiftyClicksImproveEarlyAccuracyOnShiftedCurve() {
        let personalized = PreheatPredictor()
        for i in 0..<50 {
            approach(personalized, trial: i, shifted: true, through: 33, base: Double(i))
            personalized.recordClick(at: center, targets: grid, time: Double(i) + 0.60)
        }
        var original = 0, learned = 0
        // New directions and noise phases, no click feedback on the test set.
        for i in 50..<150 {
            if approach(PreheatPredictor(), trial: i, shifted: true)?.id == grid[12].id { original += 1 }
            if approach(personalized, trial: i, shifted: true, base: Double(i))?.id == grid[12].id { learned += 1 }
            personalized.reset()
        }
        XCTAssertGreaterThan(learned, original + 10)
        XCTAssertLessThanOrEqual(personalized.adaptationNorm, 0.541)
    }

    @MainActor
    func testVeerOffAndScrollActuallyCancelSuspendedReads() async {
        for scrolling in [false, true] {
            let started = expectation(description: "Read began")
            let cancelled = expectation(description: "Read observed cancellation")
            let gate = AsyncStream<Void>.makeStream()
            defer { gate.continuation.finish() }
            let coordinator = PreheatCoordinator(read: { _, _ in
                started.fulfill()
                for await _ in gate.stream { break }
                if Task.isCancelled { cancelled.fulfill() }
            }, playback: { _ in XCTFail("A poster cannot request playback") })
            let item = PreheatDestination.poster(movie, diskOnly: false)
            coordinator.consider(id: "a", confidence: 0.72, destination: item, viewport: viewport)
            await fulfillment(of: [started], timeout: 2)
            coordinator.consider(id: "a", confidence: 0.35, destination: item, viewport: viewport)
            XCTAssertEqual(coordinator.activeID, "a")
            if scrolling { coordinator.scroll(at: 2) }
            else { coordinator.consider(id: "a", confidence: 0.349, destination: item, viewport: viewport) }
            XCTAssertNil(coordinator.activeID)
            await fulfillment(of: [cancelled], timeout: 2)
        }
    }

    @MainActor
    func testTierOneCannotBecomePlaybackAndTierTwoRequiresExplicitIntent() async {
        let posterRead = expectation(description: "Poster read")
        let playRead = expectation(description: "Play metadata read")
        let playback = expectation(description: "One explicit playback warm")
        playback.assertForOverFulfill = true
        var reads = 0, plays = 0
        let coordinator = PreheatCoordinator(read: { _, _ in
            reads += 1
            if reads == 1 { posterRead.fulfill() } else { playRead.fulfill() }
        }, playback: { _ in plays += 1; playback.fulfill() })
        let poster = PreheatDestination.poster(movie, diskOnly: false)
        let scope = PlaybackSourceAttempt.Scope(profile: UUID(), account: nil, resolverAccount: "offline")
        let play = PreheatDestination.playback(.init(item: movie, action: .play, scope: scope))
        coordinator.consider(id: "poster", confidence: 0.719, destination: poster, viewport: viewport)
        XCTAssertNil(coordinator.activeID)
        coordinator.consider(id: "poster", confidence: 1, destination: poster, viewport: viewport)
        await fulfillment(of: [posterRead], timeout: 2)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(plays, 0)
        coordinator.consider(id: "play", confidence: 0.899, destination: play, viewport: viewport)
        await fulfillment(of: [playRead], timeout: 2)
        XCTAssertEqual(plays, 0)
        for _ in 0..<10 {
            coordinator.consider(id: "play", confidence: 0.90, destination: play, viewport: viewport)
        }
        await fulfillment(of: [playback], timeout: 2)
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(plays, 1)
        coordinator.reset(endingSession: true)
    }

    @MainActor
    func testHUDDefaultsOffAndHasNoViewOrHitTargetWhileDisabled() throws {
        let view = PreheatTrackingView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let model = PreheatCoordinator(read: { _, _ in }, playback: { _ in })
        defer { view.disconnect() }
        XCTAssertFalse(PreheatPreferences.debugByDefault)
        view.configure(model, enabled: true, desktopScale: nil, debug: PreheatPreferences.debugByDefault)
        XCTAssertNil(view.hud)
        XCTAssertNil(model.overlay)
        XCTAssertTrue(view.subviews.isEmpty)
        view.configure(model, enabled: true, desktopScale: nil, debug: true)
        let hud = try XCTUnwrap(view.hud)
        XCTAssertTrue(hud === model.overlay)
        XCTAssertNil(hud.hitTest(center))
        XCTAssertNil(view.hitTest(center))
        view.configure(model, enabled: true, desktopScale: nil, debug: false)
        XCTAssertNil(model.overlay)
        XCTAssertTrue(view.subviews.isEmpty)
    }
}
