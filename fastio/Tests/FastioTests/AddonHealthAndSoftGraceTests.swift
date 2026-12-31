import Foundation
import os
import XCTest
@testable import Fastio

@MainActor
final class AddonHealthAndSoftGraceTests: XCTestCase {
    private func addon(_ name: String) -> InstalledAddon {
        InstalledAddon(name: name, manifestURL: "https://\(UUID()).invalid/manifest.json")
    }

    private nonisolated static func result(_ addon: InstalledAddon, _ streams: [Fastio.Stream]) -> StreamsLoader.FetchResult {
        .init(addonID: addon.id, name: addon.name, logo: nil, addonBase: nil, streams: streams, failed: false)
    }

    private func record(_ outcome: AddonHealthTracker.Outcome, for id: UUID, in tracker: AddonHealthTracker) throws {
        let request = try XCTUnwrap(tracker.beginRequest(for: id))
        tracker.record(outcome, for: request)
    }

    private func trip(_ id: UUID, in tracker: AddonHealthTracker) throws {
        for _ in 0..<3 { try record(.failure(URLError(.timedOut)), for: id, in: tracker) }
    }

    func testEWMAConvergesAndOrdersHealthyUnknownAndDegradedAddons() throws {
        let tracker = AddonHealthTracker()
        let first = addon("First"), second = addon("Second"), fast = addon("Fast"), slower = addon("Slower")
        let highLatency = addon("High latency"), degraded = addon("Degraded")
        try record(.success(latencyMS: 100), for: fast.id, in: tracker)
        try record(.success(latencyMS: 200), for: fast.id, in: tracker)
        XCTAssertEqual(try XCTUnwrap(tracker.snapshot(for: fast.id).ewmaMS), 130, accuracy: 0.001)
        for _ in 0..<25 { try record(.success(latencyMS: 100), for: fast.id, in: tracker) }
        XCTAssertEqual(try XCTUnwrap(tracker.snapshot(for: fast.id).ewmaMS), 100, accuracy: 0.01)
        try record(.success(latencyMS: 500), for: slower.id, in: tracker)
        try record(.success(latencyMS: 5_000), for: highLatency.id, in: tracker)
        try record(.success(latencyMS: 20), for: degraded.id, in: tracker)
        try record(.failure(URLError(.timedOut)), for: degraded.id, in: tracker)
        let ordered = tracker.prioritize([highLatency, first, slower, degraded, second, fast], now: tracker.now())
        XCTAssertEqual(ordered, [fast, slower, first, second, degraded, highLatency])
    }

    func testThreeFailuresOpenForNinetySecondsAndOneProbeRecovers() throws {
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_000))
        let tracker = AddonHealthTracker(now: { clock.withLock { $0 } })
        let id = UUID(), url = try XCTUnwrap(URL(string: "https://fixture.invalid"))
        try record(.success(latencyMS: 200), for: id, in: tracker)
        try record(.failure(AddonError.transport(description: "Request failed", url: url)), for: id, in: tracker)
        try record(.failure(URLError(.timedOut)), for: id, in: tracker)
        XCTAssertTrue(tracker.snapshot(for: id).canRequest(at: tracker.now()))
        XCTAssertEqual(tracker.snapshot(for: id).consecutiveFailures, 2)
        try record(.failure(AddonError.http(status: 503, url: url)), for: id, in: tracker)
        XCTAssertNil(tracker.beginRequest(for: id))
        clock.withLock { $0.addTimeInterval(89) }
        XCTAssertNil(tracker.beginRequest(for: id))
        clock.withLock { $0.addTimeInterval(1) }
        let probe = try XCTUnwrap(tracker.beginRequest(for: id))
        XCTAssertNil(tracker.beginRequest(for: id))
        tracker.record(.success(latencyMS: 100), for: probe)
        let recovered = tracker.snapshot(for: id)
        XCTAssertTrue(recovered.canRequest(at: tracker.now()))
        XCTAssertNil(recovered.cooldownUntil)
        XCTAssertEqual(recovered.consecutiveFailures, 0)
        XCTAssertEqual(try XCTUnwrap(recovered.ewmaMS), 170, accuracy: 0.001)
    }

    func testPlanningDoesNotReserveAProbeAndConcurrentFetchesAdmitOnlyOne() async throws {
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_000))
        let tracker = AddonHealthTracker(now: { clock.withLock { $0 } })
        let source = addon("Probe")
        try trip(source.id, in: tracker)
        clock.withLock { $0.addTimeInterval(90) }
        let plan = StreamsLoader.discoveryPlan([source], health: tracker, forceRefresh: false)
        XCTAssertEqual(plan.ordered, [source])
        let probes = await withTaskGroup(of: AddonHealthTracker.Request?.self) { group in
            for _ in 0..<16 { group.addTask { tracker.beginRequest(for: source.id) } }
            var admitted: [AddonHealthTracker.Request] = []
            for await request in group {
                if let request { admitted.append(request) }
            }
            return admitted
        }
        XCTAssertEqual(probes.count, 1)
        let waiting = StreamsLoader.discoveryPlan([source], health: tracker, forceRefresh: false)
        XCTAssertEqual(waiting.skipped.map(\.id), [source.id])
        tracker.record(.success(latencyMS: 50), for: try XCTUnwrap(probes.first))
        XCTAssertTrue(tracker.snapshot(for: source.id).canRequest(at: tracker.now()))
    }

    func testFailedProbesBackOffToACapped180SecondsAndRefreshInvalidatesOldProbe() throws {
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_000))
        let tracker = AddonHealthTracker(now: { clock.withLock { $0 } })
        let id = UUID(), other = UUID()
        try trip(id, in: tracker)
        clock.withLock { $0.addTimeInterval(90) }
        for _ in 0..<2 {
            try record(.failure(URLError(.timedOut)), for: id, in: tracker)
            clock.withLock { $0.addTimeInterval(179) }
            XCTAssertNil(tracker.beginRequest(for: id))
            clock.withLock { $0.addTimeInterval(1) }
        }
        let staleProbe = try XCTUnwrap(tracker.beginRequest(for: id))
        try trip(other, in: tracker)
        tracker.clearCooldowns(for: [id])
        tracker.record(.failure(URLError(.timedOut)), for: staleProbe)
        XCTAssertEqual(tracker.snapshot(for: id).consecutiveFailures, 0)
        XCTAssertTrue(tracker.snapshot(for: id).canRequest(at: tracker.now()))
        XCTAssertNil(tracker.beginRequest(for: other))
        XCTAssertNotNil(tracker.beginRequest(for: other, forceRefresh: true))
        XCTAssertNil(tracker.snapshot(for: other).cooldownUntil)
    }

    func testCancellationOfflineAndRateLimitsDoNotCountOrStrandAProbe() throws {
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_000))
        let tracker = AddonHealthTracker(now: { clock.withLock { $0 } })
        let id = UUID(), url = try XCTUnwrap(URL(string: "https://fixture.invalid"))
        let ignored: [Error] = [
            CancellationError(), URLError(.cancelled), URLError(.notConnectedToInternet),
            AddonError.offline(url: url), AddonError.http(status: 429, url: url),
            AddonError.http(status: 404, url: url), AddonError.decoding(description: "Invalid", url: url),
            AddonError.transport(description: "provider is temporarily unavailable", url: url)
        ]
        for error in ignored { try record(.failure(error), for: id, in: tracker) }
        XCTAssertEqual(tracker.snapshot(for: id).consecutiveFailures, 0)
        try trip(id, in: tracker)
        clock.withLock { $0.addTimeInterval(90) }
        try record(.failure(CancellationError()), for: id, in: tracker)
        XCTAssertEqual(tracker.snapshot(for: id).consecutiveFailures, 3)
        try record(.success(latencyMS: 10), for: id, in: tracker)
        XCTAssertEqual(tracker.snapshot(for: id).consecutiveFailures, 0)
    }

    func testCancelledTaskIgnoresTransportFailureEvenWhenItIsNotACancellationError() async throws {
        let tracker = AddonHealthTracker(), id = UUID()
        let request = try XCTUnwrap(tracker.beginRequest(for: id))
        let task = Task { @MainActor in
            tracker.record(.failure(URLError(.timedOut)), for: request)
        }
        // No suspension on the main actor between creating and cancelling the task.
        task.cancel()
        await task.value
        XCTAssertEqual(tracker.snapshot(for: id).consecutiveFailures, 0)
    }

    func testOpenCircuitSettlesProgressAndForceRefreshRetriesTheSameTarget() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let oldStore = StoreLocation.overrideDirectory, oldCache = ResponseCache.diskDirectoryOverride
        let oldSession = HTTP.sessionOverride
        StoreLocation.overrideDirectory = directory
        ResponseCache.diskDirectoryOverride = directory
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        HTTP.sessionOverride = session
        StubURLProtocol.install { _ in .init(status: 500) }
        let settings = Settings.shared
        let oldData = settings.perProfile, oldAddons = settings.addons
        defer {
            settings.perProfile = oldData
            AddonStore.shared.replace(oldAddons)
            StubURLProtocol.uninstall()
            session.invalidateAndCancel()
            HTTP.sessionOverride = oldSession
            ResponseCache.diskDirectoryOverride = oldCache
            StoreLocation.overrideDirectory = oldStore
            try? FileManager.default.removeItem(at: directory)
        }
        let source = addon("Fixture"), tracker = AddonHealthTracker()
        var selection = StreamSelectionSettings()
        selection.sourceScope = .addons
        settings.streamSelection = selection
        AddonStore.shared.replace([source])
        let item = MediaItem(id: "fixture-health", type: .movie, name: "Fixture")
        let target = DetailSourceTarget(item: item, video: nil, profile: settings.activeProfileID)
        let failing = StreamsLoader(health: tracker)
        for attempt in 1...3 {
            // Retry the host's locally estimated 5xx delay between attempts.
            await failing.load(item: item, video: nil, settings: settings, forceRefresh: attempt > 1, autoplayOnly: true)
            XCTAssertEqual(tracker.snapshot(for: source.id).consecutiveFailures, attempt)
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 3)
        StubURLProtocol.handler = { _ in
            .init(body: Data(#"{"streams":[{"url":"https://media.invalid/file"}]}"#.utf8))
        }
        let loader = StreamsLoader(health: tracker)
        await loader.load(item: item, video: nil, settings: settings, autoplayOnly: true)
        XCTAssertEqual(StubURLProtocol.requests.count, 3)
        XCTAssertFalse(loader.isLoading)
        XCTAssertEqual(loader.settledTarget, target)
        XCTAssertEqual(loader.totalAddons, 1)
        XCTAssertEqual(loader.completedAddons, 1)
        XCTAssertTrue(loader.pendingAddonNames.isEmpty)
        XCTAssertEqual(loader.failedAddons, [source.name])
        XCTAssertEqual(loader.addonOutcomes.map(\.id), [source.id])
        XCTAssertNil(loader.addonOutcomes.first?.count)
        XCTAssertEqual(loader.errorMessage, "No addons could be reached.")
        XCTAssertTrue(loader.emptyMessage?.contains(source.name) == true)

        await loader.load(item: item, video: nil, settings: settings, forceRefresh: true, autoplayOnly: true)
        XCTAssertEqual(StubURLProtocol.requests.count, 4)
        XCTAssertFalse(loader.isLoading)
        XCTAssertEqual(loader.settledTarget, target)
        XCTAssertTrue(loader.failedAddons.isEmpty)
        XCTAssertNil(loader.errorMessage)
        XCTAssertNil(loader.emptyMessage)
        XCTAssertEqual(loader.addonOutcomes.first?.count, 1)
        XCTAssertEqual(loader.best(for: selection)?.addonID, source.id)
        XCTAssertTrue(loader.hasPlayableSource)
        XCTAssertNotNil(tracker.snapshot(for: source.id).ewmaMS)
        XCTAssertEqual(tracker.snapshot(for: source.id).consecutiveFailures, 0)
    }

    func testDispatchOrderPreservesOriginalSourceOrderAndScoreTies() throws {
        let tracker = AddonHealthTracker()
        let preferred = addon("Preferred"), skipped = addon("Skipped"), fast = addon("Fast")
        try record(.success(latencyMS: 50), for: fast.id, in: tracker)
        try trip(skipped.id, in: tracker)
        let plan = StreamsLoader.discoveryPlan([preferred, skipped, fast], health: tracker, forceRefresh: false)
        XCTAssertEqual(plan.ordered, [fast, preferred])
        XCTAssertEqual(plan.skipped.map(\.id), [skipped.id])
        let rows = plan.ordered.flatMap { addon in
            Self.result(addon, [.init(url: "https://media.invalid/a"), .init(url: "https://media.invalid/b")])
                .scoredStreams(originalIndexByID: plan.originalIndexByID)
        }
        XCTAssertEqual(rows.map(\.sourceOrder), [200_000, 200_001, 0, 1])
        var selection = StreamSelectionSettings()
        selection.sortMode = .providerOrder
        XCTAssertEqual(selection.sorted(rows).first?.addonID, preferred.id)
        XCTAssertEqual(selection.scoreProfile.ranked(rows).first?.addonID, preferred.id)
    }

    func testAutoplayMergesBetterHitWithinGraceAndCancelsSilentTail() async throws {
        let first = addon("First"), better = addon("Better"), tail = addon("Tail")
        let released = AsyncStream<Void>.makeStream()
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        var firstHit: ContinuousClock.Instant?
        var rows: [ScoredStream] = []
        let playable = await StreamsLoader.discover(addons: [first, better, tail], servers: nil,
            autoplayOnly: true, autoplaySoftGrace: .milliseconds(100), fetchAddon: { addon in
                if addon.id == tail.id {
                    do { try await Task.sleep(for: .seconds(4)) }
                    catch { cancelled.withLock { $0 = Task.isCancelled } }
                    return Self.result(addon, [])
                }
                if addon.id == better.id {
                    for await _ in released.stream { break }
                    return Self.result(addon, [.init(url: "https://media.invalid/better", title: "2160p WEB-DL")])
                }
                return Self.result(addon, [.init(url: "https://media.invalid/first", title: "720p WEBRip")])
            }) { batch in
                guard case .addon(let result) = batch else { return false }
                if result.addonID == first.id {
                    firstHit = ContinuousClock.now
                    released.continuation.finish()
                }
                rows += result.scoredStreams(originalIndexByID: [first.id: 0, better.id: 1])
                return true
            }
        let elapsed = ContinuousClock.now - (try XCTUnwrap(firstHit))
        XCTAssertTrue(playable)
        XCTAssertTrue(cancelled.withLock { $0 })
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(95))
        XCTAssertLessThan(elapsed, .seconds(2))
        XCTAssertEqual(rows.compactMap(\.addonID), [first.id, better.id])
        XCTAssertEqual(StreamScoreProfile().ranked(rows).first?.addonID, better.id)
    }

    func testServerHitCancelsAddonAndDoesNotWaitForSlowPlugins() async {
        let ready = AsyncStream<Void>.makeStream()
        defer { ready.continuation.finish() }
        let server = ScoredStream(stream: .init(url: "https://server.invalid/movie"),
                                  addonName: "Server", addonLogo: nil, providerKind: .server)
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        var received = 0
        let playable = await StreamsLoader.discover(addons: [addon("Slow")], servers: { ([server], []) },
            autoplayOnly: true, autoplaySoftGrace: .milliseconds(30), pluginReady: ready.stream, fetchAddon: { addon in
                try? await Task.sleep(for: .seconds(4))
                cancelled.withLock { $0 = Task.isCancelled }
                return Self.result(addon, [])
            }) { batch in
                guard case .servers = batch else { return false }
                received += 1
                return true
            }
        XCTAssertTrue(playable)
        XCTAssertTrue(cancelled.withLock { $0 })
        XCTAssertEqual(received, 1)
    }

    func testLastPlayableBatchFinishesWithoutWaitingOutGraceOrPluginTail() async {
        let ready = AsyncStream<Void>.makeStream()
        let timeout = Task {
            try? await Task.sleep(for: .seconds(4))
            ready.continuation.finish()
        }
        defer { timeout.cancel() }
        let start = ContinuousClock.now
        let playable = await StreamsLoader.discover(addons: [addon("Only")], servers: nil,
            autoplayOnly: true, autoplaySoftGrace: .seconds(4), pluginReady: ready.stream, fetchAddon: { addon in
                Self.result(addon, [.init(url: "https://media.invalid/only")])
            }) { _ in true }
        XCTAssertTrue(playable)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
    }

    func testNormalDiscoveryReturnsEveryBatchDespiteEarlyHit() async {
        let addons = (0..<10).map { addon("Source \($0)") }
        let released = AsyncStream<Void>.makeStream()
        var received: [UUID] = []
        await StreamsLoader.discover(addons: addons, servers: nil, autoplayOnly: false,
            autoplaySoftGrace: .milliseconds(5), fetchAddon: { addon in
                if addon.id == addons[1].id {
                    for await _ in released.stream { break }
                    try? await Task.sleep(for: .milliseconds(30))
                }
                return Self.result(addon, [.init(url: "https://media.invalid/movie")])
            }) { batch in
                guard case .addon(let result) = batch else { return false }
                received.append(result.addonID)
                if result.addonID == addons[0].id { released.continuation.finish() }
                return true
            }
        XCTAssertEqual(received.count, addons.count)
        XCTAssertEqual(Set(received), Set(addons.map(\.id)))
    }

    func testPluginOnlyDiscoveryDistinguishesPlayableHitFromEmptyCompletion() async {
        for hit in [false, true] {
            let ready = AsyncStream<Void>.makeStream()
            var stoppedMainSpinner = false
            if hit { ready.continuation.yield(()) }
            ready.continuation.finish()
            let playable = await StreamsLoader.discover(addons: [], servers: nil, autoplayOnly: true,
                pluginReady: ready.stream, onWaitingForPlugins: { stoppedMainSpinner = true }, fetchAddon: { addon in
                    XCTFail("A plugin-only lookup must not fetch addons")
                    return Self.result(addon, [])
                }) { _ in
                    XCTFail("Plugin readiness must not be published as an addon or server")
                    return false
                }
            XCTAssertTrue(stoppedMainSpinner)
            XCTAssertEqual(playable, hit)
        }
    }

    func testEmptyPendingAndFilteredBatchesWaitForLatePlayableSource() async {
        let empty = addon("Empty"), filtered = addon("Filtered"), late = addon("Late")
        let released = AsyncStream<Void>.makeStream()
        var selection = StreamSelectionSettings()
        selection.excludedResolutions = ["720p"]
        var received: [UUID] = []
        let playable = await StreamsLoader.discover(addons: [empty, filtered, late], servers: nil,
            autoplayOnly: true, selection: selection, autoplaySoftGrace: .milliseconds(10), fetchAddon: { addon in
                if addon.id == empty.id { return Self.result(addon, []) }
                if addon.id == filtered.id {
                    return Self.result(addon, [
                        .init(externalUrl: "https://external.invalid"),
                        .init(url: "https://media.invalid/pending", name: "[TB⏳] Preparing"),
                        .init(url: "https://media.invalid/filtered", title: "720p WEB-DL")
                    ])
                }
                for await _ in released.stream { break }
                try? await Task.sleep(for: .milliseconds(60))
                return Self.result(addon, [.init(url: "https://media.invalid/late", title: "1080p WEB-DL")])
            }) { batch in
                guard case .addon(let result) = batch else { return false }
                received.append(result.addonID)
                if received.count == 2 { released.continuation.finish() }
                return true
            }
        XCTAssertTrue(playable)
        XCTAssertEqual(received.count, 3)
        XCTAssertEqual(received.last, late.id)
    }
}
