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
    private let scope = PlaybackSourceAttempt.Scope(profile: UUID(), account: nil, resolverAccount: "offline")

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

    // MARK: Play, Resume and Details controls

    /// Run every warm already queued on the main actor.
    @MainActor
    private func settle() async {
        for _ in 0..<3 { await Task(priority: .utility) { @MainActor in }.value }
    }

    @MainActor
    private func consider(_ control: ControlPreheat, _ confidence: Float, in coordinator: PreheatCoordinator) {
        coordinator.consider(id: control.id, confidence: confidence,
                             destination: control.destination, viewport: viewport)
    }

    @MainActor
    func testPlayAndResumeControlsWarmOnceAndOnlyFromNinetyPercent() async {
        let controls = [("play", ControlPreheat.play(movie, on: "test", scope: scope)),
                        ("resume", ControlPreheat.resume(movie, on: "test", scope: scope))]
        for (verb, control) in controls {
            XCTAssertEqual(control.id, verb + "/test")
            let warm = expectation(description: "\(verb) warmed")
            var warmed: [PreheatPlayback] = []
            let coordinator = PreheatCoordinator(read: { _, _ in }, playback: { intent in
                warmed.append(intent)
                warm.fulfill()
            })
            for confidence: Float in [0.72, 0.80, 0.89, 0.8999] {
                consider(control, confidence, in: coordinator)
                XCTAssertEqual(coordinator.activeID, control.id)
            }
            await settle()
            XCTAssertTrue(warmed.isEmpty, "\(verb) must stay read-only below 0.90")
            for _ in 0..<10 { consider(control, 0.90, in: coordinator) }
            await fulfillment(of: [warm], timeout: 2)
            await settle()
            XCTAssertEqual(warmed.map { String(describing: $0.action) }, [verb])
            XCTAssertEqual(warmed.map(\.item.id), [movie.id])
            XCTAssertEqual(warmed.map(\.scope), [scope])
            coordinator.reset(endingSession: true)
        }
    }

    @MainActor
    func testVeerOffAndScrollCancelSuspendedPlaybackWarms() async {
        for control in [ControlPreheat.play(movie, on: "test", scope: scope),
                        ControlPreheat.resume(movie, on: "test", scope: scope)] {
            for scrolling in [false, true] {
                let started = expectation(description: "\(control.id) began")
                let cancelled = expectation(description: "\(control.id) observed cancellation")
                let gate = AsyncStream<Void>.makeStream()
                defer { gate.continuation.finish() }
                let coordinator = PreheatCoordinator(read: { _, _ in }, playback: { _ in
                    started.fulfill()
                    for await _ in gate.stream { break }
                    if Task.isCancelled { cancelled.fulfill() }
                })
                consider(control, 0.95, in: coordinator)
                consider(control, 0.35, in: coordinator)
                XCTAssertEqual(coordinator.activeID, control.id, "A dip to 0.35 keeps the target")
                await fulfillment(of: [started], timeout: 2)
                if scrolling { coordinator.scroll(at: 2) } else { consider(control, 0.349, in: coordinator) }
                XCTAssertNil(coordinator.activeID)
                await fulfillment(of: [cancelled], timeout: 2)
            }
        }
    }

    @MainActor
    func testLeavingBeforeAPlaybackWarmStartsSkipsIt() async {
        let control = ControlPreheat.resume(movie, on: "test", scope: scope)
        for scrolling in [false, true] {
            let coordinator = PreheatCoordinator(read: { _, _ in XCTFail("Read after leaving") },
                                                 playback: { _ in XCTFail("Warmed after leaving") })
            consider(control, 1, in: coordinator)
            if scrolling { coordinator.scroll(at: 2) } else { consider(control, 0.349, in: coordinator) }
            XCTAssertNil(coordinator.activeID)
            await settle()
        }
    }

    @MainActor
    func testPlayResumeAndDetailsTargetsNeverCollide() async {
        let show = MediaItem(id: movie.id, type: .series, name: "Offline show")
        var controls: [ControlPreheat] = []
        for surface in ["home-hero/", "title-page/"] {
            for item in [movie, show] {
                let control = surface + HomeHeroEntry.id(for: item)
                controls.append(.play(item, on: control, scope: scope))
                controls.append(.resume(item, on: control, scope: scope))
                controls.append(.details(item, on: control))
            }
        }
        XCTAssertEqual(Set(controls.map(\.id)).count, 12)

        // Certainty about Details says nothing about Play or Resume beside it.
        let coordinator = PreheatCoordinator(read: { _, _ in },
                                             playback: { _ in XCTFail("Confidence crossed to another control") })
        let play = controls[0], resume = controls[1], details = controls[2]
        let path: [(ControlPreheat, Float)] = [(details, 1), (play, 0.89), (details, 1), (resume, 0.89)]
        for (control, confidence) in path {
            consider(control, confidence, in: coordinator)
            XCTAssertEqual(coordinator.activeID, control.id)
        }
        await settle()
        coordinator.reset(endingSession: true)
    }

    func testPlayOnAShowWarmsOnlyWhenItResumes() {
        XCTAssertEqual(ControlPreheat.title(movie, resumes: false, on: "test", scope: scope)?.id, "play/test")
        XCTAssertEqual(ControlPreheat.title(movie, resumes: true, on: "test", scope: scope)?.id, "resume/test")
        for type in [MediaType.series, .tv] {
            let show = MediaItem(id: "tt-show", type: type, name: "Offline show")
            XCTAssertEqual(ControlPreheat.title(show, resumes: true, on: "test", scope: scope)?.id, "resume/test")
            XCTAssertNil(ControlPreheat.title(show, resumes: false, on: "test", scope: scope))
        }
    }

    private func row(_ item: String, _ season: Int? = nil, _ episode: Int? = nil, at position: Double,
                     type: String = "series", watched: Bool = false, remote: Double? = nil) -> WatchHistoryEntry {
        WatchHistoryEntry(id: WatchHistory.key(itemID: item, season: season, episode: episode), itemID: item,
                          mediaType: type, title: item, positionSeconds: position,
                          durationSeconds: remote == nil ? 1_000 : 0, season: season, episode: episode,
                          watched: watched, remoteProgressPercent: remote)
    }

    func testOnlyATitlesNewestUnfinishedRowIsResumable() {
        // Newest first, as WatchHistory keeps them.
        let history = [
            row("halfway", 1, 3, at: 400), row("halfway", 1, 2, at: 500),
            row("finished", 1, 3, at: 950), row("finished", 1, 2, at: 500),
            row("marked", at: 0, watched: true), row("marked", 2, 1, at: 300),
            row("film", at: 600, type: "movie"), row("seen", at: 950, type: "movie"),
            row("elsewhere", 1, 1, at: 0, remote: 40)
        ]
        XCTAssertEqual(ControlPreheat.resumable(in: history).map(\.id), ["halfway:1:3", "marked:2:1", "film"])
        let recent = (0..<ControlPreheat.recentRows).map { row("other-\($0)", at: 950, type: "movie") }
        XCTAssertTrue(ControlPreheat.resumable(in: recent + history).isEmpty)
    }

    func testPlayOnHomeLeavesPrefetchedRowsToThePrefetcher() {
        let history = [
            row("film", at: 600, type: "movie"), row("show", 1, 2, at: 400),
            row("later", at: 300, type: "movie"), row("finished", 1, 1, at: 950)
        ]
        let shelf = Array(history.prefix(3))
        func target(_ id: String, _ type: MediaType, _ shelf: [WatchHistoryEntry]) -> String {
            ControlPreheat.home(MediaItem(id: id, type: type, name: id), history: history, shelf: shelf,
                                on: "test", scope: scope).id
        }
        XCTAssertEqual(ControlPreheat.prefetched(shelf), ["film", "show:1:2"])
        XCTAssertEqual(target("film", .movie, shelf), "details/test")
        XCTAssertEqual(target("show", .series, shelf), "details/test")
        XCTAssertEqual(target("later", .movie, shelf), "resume/test")
        XCTAssertEqual(target("unseen", .movie, shelf), "play/test")
        XCTAssertEqual(target("finished", .series, shelf), "details/test")

        // With Continue Watching hidden, Home prefetches nothing.
        XCTAssertEqual(target("film", .movie, []), "resume/test")
        XCTAssertEqual(target("show", .series, []), "resume/test")

        // One number can name a film and a show. Neither borrows the other's row.
        XCTAssertEqual(target("show", .movie, shelf), "play/test")
        XCTAssertEqual(target("later", .series, shelf), "details/test")

        // A next-up card has no position to prefetch, but still takes a place.
        XCTAssertEqual(ControlPreheat.prefetched([row("next", 1, 2, at: 0, remote: 0)] + shelf), ["film"])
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
