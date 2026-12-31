import Foundation
import os
import XCTest
@testable import Fastio

@MainActor
final class PluginStreamSourcesHealthTests: XCTestCase {
    private let item = MediaItem(id: "tmdb:603", type: .movie, name: "Fixture")

    private func sources(_ ids: [String]) -> [PluginExecutionSource] {
        let scrapers = ids.map {
            PluginManifestScraper(id: $0, name: "Provider \($0)", version: "1", filename: "fixture.js",
                                  supportedTypes: nil, enabled: nil, supportedPlatforms: nil,
                                  disabledPlatforms: nil, hasSettings: nil)
        }
        let manifest = PluginManifest(name: "Fixture", version: "1", description: nil, scrapers: scrapers)
        let repository = PluginRepositoryEntry(address: "https://fixture.invalid/manifest.json", manifest: manifest)
        return scrapers.map { PluginExecutionSource(repository: repository, scraper: $0, code: "") }
    }

    private func record(_ outcome: PluginHealthTracker.Outcome, for source: PluginExecutionSource,
                        in health: PluginHealthTracker) throws {
        let request = try XCTUnwrap(health.beginRequest(for: source.healthKey))
        health.record(outcome, for: request)
    }

    private func trip(_ source: PluginExecutionSource, in health: PluginHealthTracker) throws {
        for _ in 0..<3 { try record(.failure(URLError(.timedOut)), for: source, in: health) }
    }

    /// Each runner has its own cancellation-aware gate. Timeouts only guard against
    /// a deadlock. No assertion depends on sleeping for a particular duration.
    @MainActor private final class PausedRuns {
        let ready = XCTestExpectation(description: "Initial runners are waiting")
        private var gates: [String: AsyncStream<Void>.Continuation] = [:]
        private var open = false
        private(set) var started: [String] = []
        private(set) var cancelled: [String] = []
        private(set) var active = 0
        private(set) var peak = 0
        var current = true

        init(count: Int = 2) { ready.expectedFulfillmentCount = count }

        func run(_ source: PluginExecutionSource, _ identifier: String) async throws -> [PluginStreamResult] {
            XCTAssertEqual(identifier, "603")
            let id = source.scraper.id
            started.append(id)
            active += 1
            peak = max(peak, active)
            defer { active -= 1 }
            if !open {
                let gate = AsyncStream<Void>.makeStream()
                gates[id] = gate.continuation
                if started.count <= ready.expectedFulfillmentCount { ready.fulfill() }
                for await _ in gate.stream { break }
                gates[id] = nil
            } else {
                await Task.yield()
            }
            if Task.isCancelled {
                cancelled.append(id)
                // Some runtimes report an ordinary error when stopped.
                throw SourceServiceError.invalidResponse
            }
            return [PluginStreamResult(title: "Fixture", name: nil, url: "https://media.invalid/\(id)",
                                       quality: "1080p", headers: nil)]
        }

        func release(_ id: String) { gates[id]?.finish() }

        func releaseAll() {
            open = true
            for gate in gates.values { gate.finish() }
        }
    }

    private func result(of task: Task<[String], Never>) async throws -> [String] {
        let value = await bounded(3) { await task.value }
        if value == nil { task.cancel() }
        return try XCTUnwrap(value)
    }

    func testFastSecondPluginPublishesWhileFirstIsBlocked() async throws {
        let plugins = sources(["slow", "fast"]), runs = PausedRuns()
        let published = expectation(description: "Fast plugin reached onStreams")
        var rows: [ScoredStream] = []
        var pending = plugins.count
        let task = Task { @MainActor in
            await PluginStreamSources.load(sources: plugins, item: item, health: PluginHealthTracker(),
                runner: { try await runs.run($0, $1) }, onStreams: { batch in
                    rows += batch
                    if batch.first?.pluginScraperID == "fast" { published.fulfill() }
                }, onPluginFinished: { pending -= 1 })
        }
        defer { runs.releaseAll(); task.cancel() }
        await fulfillment(of: [runs.ready], timeout: 3)
        runs.release("fast")
        await fulfillment(of: [published], timeout: 3)
        XCTAssertEqual(runs.active, 1)
        XCTAssertEqual(pending, 1)
        XCTAssertEqual(rows.compactMap(\.pluginScraperID), ["fast"])
        XCTAssertEqual(rows.map(\.sourceOrder), [5_000_001])

        runs.release("slow")
        let failures = try await result(of: task)
        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(rows.compactMap(\.pluginScraperID), ["fast", "slow"])
        XCTAssertEqual(rows.map(\.sourceOrder), [5_000_001, 5_000_000])
    }

    func testPrioritizedDispatchCapsConcurrencyAndKeepsOriginalSourceOrder() async throws {
        let plugins = sources((0..<12).map { "p\($0)" }), runs = PausedRuns()
        let health = PluginHealthTracker(now: { Date(timeIntervalSince1970: 1_000) })
        try record(.success(latencyMS: 200), for: plugins[10], in: health)
        try record(.success(latencyMS: 100), for: plugins[11], in: health)
        try trip(plugins[2], in: health)
        var rows: [ScoredStream] = []
        var pending = plugins.count
        let task = Task { @MainActor in
            await PluginStreamSources.load(sources: plugins, item: item, health: health,
                runner: { try await runs.run($0, $1) }, onStreams: { rows += $0 }, onPluginFinished: { pending -= 1 })
        }
        defer { runs.releaseAll(); task.cancel() }
        await fulfillment(of: [runs.ready], timeout: 3)
        XCTAssertEqual(runs.started.sorted(), ["p10", "p11"])
        XCTAssertEqual(pending, plugins.count - 1, "The tripped scraper must finish without waiting for a slot")
        runs.releaseAll()
        let failures = try await result(of: task)
        XCTAssertEqual(failures, [plugins[2].scraper.name])
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(PluginStreamSources.maxConcurrentPlugins, 2)
        XCTAssertEqual(runs.peak, 2)
        XCTAssertEqual(runs.active, 0)
        let expected = plugins.indices.filter { $0 != 2 }
        let ordered = rows.sorted { $0.sourceOrder < $1.sourceOrder }
        XCTAssertEqual(ordered.map(\.sourceOrder), expected.map { 5_000_000 + $0 })
        XCTAssertEqual(ordered.compactMap(\.pluginScraperID), expected.map { plugins[$0].scraper.id })
    }

    func testParentCancellationStopsBothRunsAndFinishesQueuedSources() async throws {
        let plugins = sources((0..<8).map { "p\($0)" }), runs = PausedRuns()
        let health = PluginHealthTracker()
        var pending = plugins.count
        let task = Task { @MainActor in
            await PluginStreamSources.load(sources: plugins, item: item, health: health,
                runner: { try await runs.run($0, $1) }, onStreams: { _ in XCTFail("Cancelled batch") },
                onPluginFinished: { pending -= 1 })
        }
        defer { runs.releaseAll(); task.cancel() }
        await fulfillment(of: [runs.ready], timeout: 3)
        task.cancel()
        let failures = try await result(of: task)
        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(runs.started.sorted(), ["p0", "p1"])
        XCTAssertEqual(runs.cancelled.sorted(), ["p0", "p1"])
        XCTAssertEqual(runs.active, 0)
        for plugin in plugins {
            let state = health.snapshot(for: plugin.healthKey)
            XCTAssertEqual(state.consecutiveFailures, 0)
            XCTAssertNil(state.ewmaMS)
        }
    }

    func testCancelledSlotWaiterExitsBeforeTheHolderReleases() async {
        let slots = PluginSlots(limit: 1)
        let acquired = await slots.acquire()
        XCTAssertTrue(acquired)
        defer { slots.release() }
        let waiting = expectation(description: "Another load needs the occupied slot")
        let waiter = Task { @MainActor in
            waiting.fulfill()
            let admitted = await slots.acquire()
            if admitted { slots.release() }
            return admitted
        }
        await fulfillment(of: [waiting], timeout: 3)
        waiter.cancel()
        let admitted = await bounded(3) { await waiter.value }
        XCTAssertEqual(admitted, false)
    }

    func testProfileChangeDropsInFlightRowsAndDrainsQueuedSources() async throws {
        let plugins = sources(["one", "two", "queued"]), runs = PausedRuns()
        let health = PluginHealthTracker()
        var pending = plugins.count
        let task = Task { @MainActor in
            await PluginStreamSources.load(sources: plugins, item: item, health: health,
                isCurrent: { runs.current }, runner: { try await runs.run($0, $1) },
                onStreams: { _ in XCTFail("Stale profile batch") }, onPluginFinished: { pending -= 1 })
        }
        defer { runs.releaseAll(); task.cancel() }
        await fulfillment(of: [runs.ready], timeout: 3)
        runs.current = false
        runs.releaseAll()
        let failures = try await result(of: task)
        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(runs.started.sorted(), ["one", "two"])
        for plugin in plugins {
            let state = health.snapshot(for: plugin.healthKey)
            XCTAssertNil(state.ewmaMS)
            XCTAssertEqual(state.consecutiveFailures, 0)
        }
    }

    func testEWMAOrdersHealthyUnknownAndDegradedScrapersPerRepository() throws {
        let health = PluginHealthTracker(now: { Date(timeIntervalSince1970: 1_000) })
        let plugins = sources(["high", "unknown1", "slower", "failed", "unknown2", "fast", "tripped"])
        try record(.success(latencyMS: 4_000), for: plugins[0], in: health)
        try record(.success(latencyMS: 3_999), for: plugins[2], in: health)
        try record(.success(latencyMS: 10), for: plugins[3], in: health)
        try record(.failure(SourceServiceError.invalidResponse), for: plugins[3], in: health)
        try record(.success(latencyMS: 100), for: plugins[5], in: health)
        try record(.success(latencyMS: 200), for: plugins[5], in: health)
        try trip(plugins[6], in: health)
        let other = sources(["tripped"])[0]
        let ordered = health.prioritize(plugins + [other], now: health.now())
        XCTAssertEqual(ordered.map(\.healthKey), [plugins[5], plugins[2], plugins[1], plugins[4], other,
                                                plugins[3], plugins[0]].map(\.healthKey))
        let latency = try XCTUnwrap(health.snapshot(for: plugins[5].healthKey).ewmaMS)
        XCTAssertEqual(latency, 130, accuracy: 0.001)
    }

    func testThreeFailuresSkipForNinetySecondsAndOnlyOneProbeRecovers() async throws {
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_000))
        let health = PluginHealthTracker(now: { clock.withLock { $0 } })
        let plugins = sources(["one"]), source = plugins[0]
        var pending = 0
        for attempt in 1...3 {
            pending += 1
            let failures = await PluginStreamSources.load(sources: plugins, item: item, health: health,
                runner: { _, _ in throw SourceServiceError.unsupported("Plugin timed out") },
                onStreams: { _ in XCTFail("Failed batch") }, onPluginFinished: { pending -= 1 })
            XCTAssertEqual(failures, [source.scraper.name])
            XCTAssertEqual(health.snapshot(for: source.healthKey).consecutiveFailures, attempt)
            XCTAssertEqual(pending, 0)
        }
        clock.withLock { $0.addTimeInterval(89) }
        @MainActor func assertSkipped() async {
            pending += 1
            let skipped = await PluginStreamSources.load(sources: plugins, item: item, health: health,
                runner: { _, _ in XCTFail("Circuit should be open"); return [] },
                onStreams: { _ in XCTFail("Skipped batch") }, onPluginFinished: { pending -= 1 })
            XCTAssertEqual(skipped, [source.scraper.name])
            XCTAssertEqual(pending, 0)
        }
        await assertSkipped()
        clock.withLock { $0.addTimeInterval(1) }
        let runs = PausedRuns(count: 1)
        var hits = 0
        var probeFinished = 0
        let probe = Task { @MainActor in
            await PluginStreamSources.load(sources: plugins, item: item, health: health,
                runner: { try await runs.run($0, $1) }, onStreams: { hits += $0.count },
                onPluginFinished: { probeFinished += 1 })
        }
        defer { runs.releaseAll(); probe.cancel() }
        await fulfillment(of: [runs.ready], timeout: 3)
        await assertSkipped()
        runs.releaseAll()
        let failures = try await result(of: probe)
        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(hits, 1)
        XCTAssertEqual(probeFinished, 1)
        let recovered = health.snapshot(for: source.healthKey)
        XCTAssertNil(recovered.cooldownUntil)
        XCTAssertEqual(recovered.consecutiveFailures, 0)
        XCTAssertNotNil(recovered.ewmaMS)
        XCTAssertTrue(recovered.canRequest(at: health.now()))
    }

    func testQueuedProbeIsUnreservedAndRechecksAdmissionAfterAnotherLoadWins() async throws {
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_000))
        let health = PluginHealthTracker(now: { clock.withLock { $0 } })
        let plugins = sources(["one", "two", "probe"]), runs = PausedRuns()
        let key = plugins[2].healthKey
        try trip(plugins[2], in: health)
        clock.withLock { $0.addTimeInterval(90) }
        var pending = plugins.count
        let task = Task { @MainActor in
            await PluginStreamSources.load(sources: plugins, item: item, health: health,
                runner: { try await runs.run($0, $1) }, onStreams: { _ in }, onPluginFinished: { pending -= 1 })
        }
        defer { runs.releaseAll(); task.cancel() }
        await fulfillment(of: [runs.ready], timeout: 3)
        XCTAssertEqual(pending, 3)
        let probes = await withTaskGroup(of: PluginHealthTracker.Request?.self) { group in
            for _ in 0..<16 { group.addTask { health.beginRequest(for: key) } }
            var admitted: [PluginHealthTracker.Request] = []
            for await request in group {
                if let request { admitted.append(request) }
            }
            return admitted
        }
        XCTAssertEqual(probes.count, 1)
        runs.releaseAll()
        let failures = try await result(of: task)
        XCTAssertEqual(failures, [plugins[2].scraper.name])
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(runs.started.sorted(), ["one", "two"])
        XCTAssertFalse(health.snapshot(for: key).canRequest(at: health.now()))
        health.record(.success(latencyMS: 10), for: try XCTUnwrap(probes.first))
        XCTAssertTrue(health.snapshot(for: key).canRequest(at: health.now()))
    }

    func testFailedProbesBackOffToCapped180SecondsAndIgnoreLateReplies() throws {
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_000))
        let health = PluginHealthTracker(now: { clock.withLock { $0 } })
        let source = sources(["one"])[0], key = source.healthKey
        let stale = try XCTUnwrap(health.beginRequest(for: key))
        try trip(source, in: health)
        health.record(.success(latencyMS: 1), for: stale)
        XCTAssertNil(health.beginRequest(for: key))
        XCTAssertNil(health.snapshot(for: key).ewmaMS)
        clock.withLock { $0.addTimeInterval(90) }
        for _ in 0..<2 {
            let probe = try XCTUnwrap(health.beginRequest(for: key))
            XCTAssertNil(health.beginRequest(for: key))
            health.record(.failure(URLError(.timedOut)), for: probe)
            clock.withLock { $0.addTimeInterval(179) }
            XCTAssertNil(health.beginRequest(for: key))
            clock.withLock { $0.addTimeInterval(1) }
        }
        try record(.success(latencyMS: 100), for: source, in: health)
        XCTAssertNil(health.snapshot(for: key).cooldownUntil)
        XCTAssertEqual(health.snapshot(for: key).consecutiveFailures, 0)
    }

    func testCancellationDoesNotPenalizeOrStrandARecoveryProbe() async throws {
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_000))
        let health = PluginHealthTracker(now: { clock.withLock { $0 } })
        let source = sources(["one"])[0], key = source.healthKey
        try record(.failure(URLError(.cancelled)), for: source, in: health)
        XCTAssertEqual(health.snapshot(for: key).consecutiveFailures, 0)
        try trip(source, in: health)
        clock.withLock { $0.addTimeInterval(90) }
        var finished = 0
        let failures = await PluginStreamSources.load(sources: [source], item: item, health: health,
            runner: { _, _ in throw CancellationError() }, onStreams: { _ in XCTFail("Cancelled batch") },
            onPluginFinished: { finished += 1 })
        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(finished, 1)
        let cancelled = try XCTUnwrap(health.beginRequest(for: key))
        let task = Task { @MainActor in
            health.record(.failure(SourceServiceError.invalidResponse), for: cancelled)
        }
        task.cancel()
        await task.value
        XCTAssertEqual(health.snapshot(for: key).consecutiveFailures, 3)
        let next = try XCTUnwrap(health.beginRequest(for: key))
        health.record(.success(latencyMS: 1), for: cancelled)
        XCTAssertNil(health.beginRequest(for: key), "A stale reply cannot release a newer probe")
        health.record(.success(latencyMS: 100), for: next)
        XCTAssertEqual(health.snapshot(for: key).ewmaMS, 100)
    }

    func testEmptySuccessBreaksTheFailureStreak() async throws {
        let health = PluginHealthTracker()
        let source = sources(["empty"])[0]
        for _ in 0..<2 { try record(.failure(SourceServiceError.invalidResponse), for: source, in: health) }
        var finished = 0
        let failures = await PluginStreamSources.load(sources: [source], item: item, health: health,
            runner: { _, _ in [] }, onStreams: { _ in XCTFail("Empty batch") },
            onPluginFinished: { finished += 1 })
        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(finished, 1)
        XCTAssertNotNil(health.snapshot(for: source.healthKey).ewmaMS)
        try record(.failure(URLError(.timedOut)), for: source, in: health)
        XCTAssertEqual(health.snapshot(for: source.healthKey).consecutiveFailures, 1)
        XCTAssertNil(health.snapshot(for: source.healthKey).cooldownUntil)
    }

    func testMissingIdentityFinishesSkippedAndReadySourcesExactlyOnce() async throws {
        let health = PluginHealthTracker(now: { Date(timeIntervalSince1970: 1_000) })
        let plugins = sources(["one", "tripped", "two"])
        try trip(plugins[1], in: health)
        var pending = plugins.count
        let missing = MediaItem(id: "fixture", type: .movie, name: "Missing identity")
        let failures = await PluginStreamSources.load(sources: plugins, item: missing, health: health,
            runner: { _, _ in XCTFail("A scraper needs a TMDB identity"); return [] },
            onStreams: { _ in XCTFail("Missing identity batch") }, onPluginFinished: { pending -= 1 })
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(failures.count, 2)
        XCTAssertEqual(failures.first, plugins[1].scraper.name)
        XCTAssertTrue(failures.last?.contains("TMDB") == true)
    }
}
