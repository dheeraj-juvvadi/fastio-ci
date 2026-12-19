import XCTest
@testable import Fastio

/// No shared credentials, HTTP transport, system path monitor or real sleeps.
@MainActor
final class ScrobbleCodexDeliveryTests: XCTestCase {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("scrobble-tests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func event(_ action: TrackingScrobbleAction, _ profile: UUID?, episode: Int? = nil,
                       position: Double = 60, at: TimeInterval = 200) -> PlaybackScrobbleEvent {
        let id = episode == nil ? "tt1234567" : "tmdb:17"
        let season: Int? = episode == nil ? nil : 2
        let row = WatchHistoryEntry(id: WatchHistory.key(itemID: id, season: season, episode: episode),
            itemID: id, mediaType: episode == nil ? "movie" : "series", title: "Fixture",
            poster: "sensitive-artwork-url", positionSeconds: position, durationSeconds: 240,
            updatedAt: Date(timeIntervalSince1970: at), season: season, episode: episode,
            sourceVideoID: "private-source-id")
        return PlaybackScrobbleEvent(action: action, profileID: profile, entry: row)
    }

    func testLaunchDiscardsUnscopedLegacyStopOnceAndPreservesBoundDeliveries() throws {
        struct Legacy: Encodable {
            let entry: WatchHistoryEntry
            let percent: Double
            let attempts = 1
        }
        let root = try directory()
        let profile = UUID()
        let row = event(.stop, profile, episode: 3).entry
        let legacy = root.appendingPathComponent("pending-scrobble.json")
        try JSONEncoder().encode(Legacy(entry: row, percent: 25)).write(to: legacy)
        let decoded = try XCTUnwrap(PendingScrobbleStopStore.load(from: legacy))
        XCTAssertNil(decoded.profileID)
        let scoped = PendingScrobbleStop(entry: row, percent: 25, profileID: profile,
            provider: .trakt, deliveryID: UUID(), grant: "first")
        PendingScrobbleStopStore.saveDelivery(scoped, in: root)
        var logs: [String] = []
        for _ in 0..<2 {
            XCTAssertEqual(PendingScrobbleStopStore.loadAll(in: root) { logs.append($0) }, [scoped])
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertEqual(logs.count, 1)
        let message = try XCTUnwrap(logs.first)
        XCTAssertFalse(message.contains(row.id))
        XCTAssertFalse(message.contains(profile.uuidString))
    }

    func testMismatchedFileCannotAcknowledgeAnotherStop() throws {
        let root = try directory()
        let owner = UUID()
        let row = PendingScrobbleStop(entry: event(.stop, owner).entry, percent: 25,
            profileID: owner, provider: .simkl, deliveryID: UUID(), grant: "current")
        PendingScrobbleStopStore.saveDelivery(row, in: root)
        let wrong = root.appendingPathComponent("pending-scrobble/\(UUID()).json")
        PendingScrobbleStopStore.save(row, to: wrong)
        XCTAssertEqual(PendingScrobbleStopStore.loadAll(in: root), [row])
        XCTAssertFalse(FileManager.default.fileExists(atPath: wrong.path))
    }

    func testCleanupSkipsUnrelatedFilesDirectoriesAndLinks() throws {
        let root = try directory()
        let manager = FileManager.default
        let folder = root.appendingPathComponent("pending-scrobble")
        let unrelated = folder.appendingPathComponent("notes.json")
        let id = UUID()
        let subdirectory = folder.appendingPathComponent(id.uuidString + ".json")
        let link = folder.appendingPathComponent(UUID().uuidString + ".json")
        try manager.createDirectory(at: subdirectory, withIntermediateDirectories: true)
        let contents = Data("unrelated".utf8)
        try contents.write(to: unrelated)
        try manager.createSymbolicLink(at: link, withDestinationURL: unrelated)
        XCTAssertTrue(PendingScrobbleStopStore.loadAll(in: root).isEmpty)
        PendingScrobbleStopStore.clearDelivery(id, in: root)
        XCTAssertTrue(manager.fileExists(atPath: subdirectory.path))
        XCTAssertEqual(try Data(contentsOf: unrelated), contents)
        XCTAssertEqual(try Data(contentsOf: link), contents)
    }

    func testQueuedMovieAndEpisodeKeepTheOriginalProfileAndArrivalOrder() async throws {
        let root = try directory()
        let first = UUID(), second = UUID()
        var sent: [ScrobbleRequest] = []
        let runtime = TrackingScrobbleRuntime(directory: root,
            grant: { owner, provider in provider == .simkl ? owner.uuidString : nil },
            send: { request in await Task.yield(); sent.append(request) })
        runtime.submit(event(.start, first, episode: 1))
        runtime.submit(event(.pause, first, episode: 1))
        runtime.submit(event(.start, first, episode: 1, position: 30))
        runtime.submit(event(.stop, first, episode: 1, position: 30))
        runtime.submit(event(.start, second))
        runtime.submit(event(.stop, second))
        runtime.submit(event(.stop, nil))
        runtime.submit(event(.stop, second), to: runtime.targets(for: first))
        await runtime.waitUntilIdle()
        let episodes = sent.filter { $0.target.profileID == first }
        let movies = sent.filter { $0.target.profileID == second }
        XCTAssertEqual(episodes.map(\.action), [.start, .pause, .start, .stop])
        XCTAssertEqual(episodes.map(\.percent), [25, 25, 12.5, 12.5])
        XCTAssertTrue(episodes.allSatisfy {
            $0.media.kind == .show && $0.media.season == 2 && $0.media.episode == 1
                && $0.media.ids.tmdb == 17 && $0.target.grant == first.uuidString
        })
        XCTAssertEqual(movies.map(\.action), [.start, .stop])
        XCTAssertTrue(movies.allSatisfy { $0.media.kind == .movie && $0.media.ids.imdb == "tt1234567" })
        XCTAssertEqual(sent.count, 6)
        XCTAssertTrue(PendingScrobbleStopStore.loadAll(in: root).isEmpty)
    }

    func testEachProviderCommitsBeforeSendingAndOnlyTheFailedStopRetries() async throws {
        let root = try directory()
        let profile = UUID()
        var now = Date(timeIntervalSince1970: 1_000)
        var sent: [ScrobbleRequest] = []
        var waits: [TimeInterval] = []
        let runtime = TrackingScrobbleRuntime(directory: root,
            grant: { _, provider in provider == .mdblist ? nil : "fixture" },
            send: { request in
                let rows = PendingScrobbleStopStore.loadAll(in: root)
                let persisted = try XCTUnwrap(rows.first { $0.deliveryID == request.id })
                XCTAssertEqual(persisted.profileID, profile)
                XCTAssertEqual(persisted.provider, request.target.provider)
                XCTAssertEqual(persisted.attempts, request.attempts)
                XCTAssertNil(persisted.entry.poster)
                XCTAssertNil(persisted.entry.sourceVideoID)
                sent.append(request)
                if request.target.provider == .simkl && request.attempts == 0 {
                    throw TrackingError.rateLimited(retryAfter: 85)
                }
            }, now: { now }, sleep: { delay in waits.append(delay); now.addTimeInterval(delay) })
        runtime.submit(event(.stop, profile))
        await runtime.waitUntilIdle()
        let retries = sent.filter { $0.target.provider == .simkl }
        XCTAssertEqual(retries.map(\.attempts), [0, 1])
        XCTAssertEqual(Set(retries.map(\.id)).count, 1)
        XCTAssertEqual(sent.filter { $0.target.provider == .trakt }.count, 1)
        XCTAssertEqual(Set(sent.map(\.id)).count, 2)
        XCTAssertEqual(waits, [85])
        XCTAssertTrue(PendingScrobbleStopStore.loadAll(in: root).isEmpty)
    }

    func testOfflineStopsSurviveRetryAndRelaunchAndDrainOnceOnReconnect() async throws {
        let root = try directory()
        let profile = UUID()
        var now = Date(timeIntervalSince1970: 1_000)
        var sent: [ScrobbleRequest] = []
        var waits: [TimeInterval] = []
        let first = TrackingScrobbleRuntime(directory: root,
            grant: { _, provider in provider == .simkl ? "login" : nil },
            send: { request in
                sent.append(request)
                throw URLError(.notConnectedToInternet)
            }, now: { now }, sleep: { delay in waits.append(delay); now.addTimeInterval(delay) })
        first.submit(event(.stop, profile, episode: 1, position: 72, at: 10))
        await first.waitUntilIdle()
        XCTAssertEqual(sent.map(\.attempts), [0, 1])
        XCTAssertEqual(waits, [30])
        first.connectivityChanged(online: false)
        first.submit(event(.pause, profile, episode: 2))
        first.submit(event(.stop, profile, episode: 2, at: 20))
        await first.waitUntilIdle()
        XCTAssertEqual(sent.count, 2)
        first.terminate()
        let pending = PendingScrobbleStopStore.loadAll(in: root)
        XCTAssertEqual(pending.map(\.attempts), [1, 0])
        XCTAssertEqual(pending.map(\.entry.episode), [1, 2])

        var replayed: [ScrobbleRequest] = []
        let restored = TrackingScrobbleRuntime(directory: root,
            grant: { owner, provider in owner == profile && provider == .simkl ? "login" : nil },
            send: { replayed.append($0) }, now: { now },
            sleep: { _ in XCTFail("The retry deadline already passed") })
        restored.connectivityChanged(online: false)
        restored.start()
        restored.start()
        await restored.waitUntilIdle()
        XCTAssertTrue(replayed.isEmpty)
        restored.connectivityChanged(online: true)
        restored.connectivityChanged(online: true)
        restored.retryPending()
        await restored.waitUntilIdle()
        XCTAssertEqual(replayed.map(\.media.episode), [1, 2])
        XCTAssertEqual(replayed.map(\.percent), [30, 25])
        XCTAssertEqual(replayed.map(\.id), pending.compactMap(\.deliveryID))
        XCTAssertTrue(PendingScrobbleStopStore.loadAll(in: root).isEmpty)
    }

    func testRelaunchHonoursOutstandingRetryDeadlineAndRejectsPermanentErrors() async throws {
        let root = try directory()
        let owner = UUID()
        let now = Date(timeIntervalSince1970: 300)
        let row = PendingScrobbleStop(entry: event(.stop, owner).entry, percent: 110, attempts: 1,
            profileID: owner, provider: .simkl, deliveryID: UUID(), grant: "auth",
            retryAt: now.addingTimeInterval(46))
        PendingScrobbleStopStore.saveDelivery(row, in: root)
        var waits: [TimeInterval] = []
        var seen: [Double] = []
        let runtime = TrackingScrobbleRuntime(directory: root, grant: { _, _ in "auth" },
            send: { request in
                seen.append(request.percent)
                throw TrackingError.http(status: 401, body: "", provider: "Simkl")
            }, now: { now }, sleep: { waits.append($0) })
        runtime.start()
        await runtime.waitUntilIdle()
        runtime.retryPending()
        await runtime.waitUntilIdle()
        XCTAssertEqual(waits, [46])
        XCTAssertEqual(seen, [100])
        XCTAssertTrue(PendingScrobbleStopStore.loadAll(in: root).isEmpty)
    }

    func testManualSyncOnlyReplaysTheRequestedProfilesStops() async throws {
        let root = try directory()
        let first = UUID(), second = UUID()
        var available = false
        var delivered: [UUID] = []
        var now = Date(timeIntervalSince1970: 400)
        let runtime = TrackingScrobbleRuntime(directory: root,
            grant: { _, provider in provider == .simkl ? "current" : nil },
            send: { request in
                guard available else { throw TrackingError.transport("offline") }
                delivered.append(request.target.profileID)
            }, now: { now }, sleep: { now.addTimeInterval($0) })
        runtime.submit(event(.stop, first))
        runtime.submit(event(.stop, second))
        await runtime.waitUntilIdle()
        XCTAssertEqual(PendingScrobbleStopStore.loadAll(in: root).count, 2)
        available = true
        runtime.retryPending(for: second)
        await runtime.waitUntilIdle()
        XCTAssertEqual(delivered, [second])
        XCTAssertEqual(PendingScrobbleStopStore.loadAll(in: root).map(\.profileID), [first])
        runtime.retryPending(for: first)
        await runtime.waitUntilIdle()
        XCTAssertEqual(delivered, [second, first])
        XCTAssertTrue(PendingScrobbleStopStore.loadAll(in: root).isEmpty)
    }

    func testOnlyStopsAreDurableAndTraktSpacingIncludesResume() async throws {
        let root = try directory()
        let profile = UUID()
        var now = Date(timeIntervalSince1970: 100)
        var stamps: [Date] = []
        let runtime = TrackingScrobbleRuntime(directory: root,
            grant: { _, provider in provider == .trakt ? "login" : nil },
            send: { _ in
                stamps.append(now)
                XCTAssertTrue(PendingScrobbleStopStore.loadAll(in: root).isEmpty)
                throw TrackingError.transport("offline")
            }, now: { now }, sleep: { now.addTimeInterval($0) })
        runtime.submit(event(.start, profile))
        runtime.submit(event(.pause, profile))
        runtime.submit(event(.start, profile))
        await runtime.waitUntilIdle()
        runtime.retryPending()
        await runtime.waitUntilIdle()
        XCTAssertEqual(stamps.map(\.timeIntervalSince1970), [100, 101, 102])
        XCTAssertTrue(PendingScrobbleStopStore.loadAll(in: root).isEmpty)
    }
}

extension ScrobbleCodexDeliveryTests {
    func testDeletingOneProfileDuringRetryCancelsOnlyItsPendingWork() async throws {
        let root = try directory()
        let removed = UUID(), retained = UUID()
        var sent: [ScrobbleRequest] = []
        weak var instance: TrackingScrobbleRuntime?
        let runtime = TrackingScrobbleRuntime(directory: root,
            grant: { _, provider in provider == .simkl ? "login" : nil },
            send: { request in
                sent.append(request)
                if request.target.profileID == removed { throw TrackingError.transport("offline") }
            }, now: { Date(timeIntervalSince1970: 5) }, sleep: { delay in
                XCTAssertEqual(delay, 30)
                instance?.discard(profileID: removed)
            })
        instance = runtime
        runtime.submit(event(.stop, removed, episode: 1))
        runtime.submit(event(.stop, removed, episode: 2))
        runtime.submit(event(.stop, retained, episode: 3))
        await runtime.waitUntilIdle()
        XCTAssertEqual(sent.filter { $0.target.profileID == removed }.map(\.media.episode), [1])
        XCTAssertEqual(sent.filter { $0.target.profileID == retained }.map(\.media.episode), [3])
        XCTAssertTrue(PendingScrobbleStopStore.loadAll(in: root).isEmpty)
    }

    func testDeletionBetweenLaunchScanAndReplayWinsEvenIfCredentialsRemain() async throws {
        let root = try directory()
        let first = UUID(), second = UUID(), deleted = UUID()
        for (owner, episode) in [(first, 1), (first, 2), (second, 1), (deleted, 1)] {
            let row = PendingScrobbleStop(entry: event(.stop, owner, episode: episode).entry,
                percent: 25, profileID: owner, provider: .simkl, deliveryID: UUID(), grant: "current")
            PendingScrobbleStopStore.saveDelivery(row, in: root)
        }
        var sent: [ScrobbleRequest] = []
        let runtime = TrackingScrobbleRuntime(directory: root,
            grant: { _, _ in "current" }, send: { sent.append($0) })
        runtime.start()
        runtime.discard(profileID: first, entryKey: event(.stop, first, episode: 1).entry.id)
        runtime.discard(profileID: deleted)
        await runtime.waitUntilIdle()
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent.filter { $0.target.profileID == first }.map(\.media.episode), [2])
        XCTAssertEqual(sent.filter { $0.target.profileID == second }.map(\.media.episode), [1])
        XCTAssertTrue(PendingScrobbleStopStore.loadAll(in: root).isEmpty)
    }

    func testQuitBeforeLaunchCallbackStillCommitsDeletionWithoutTouchingOtherRows() async throws {
        let root = try directory()
        let owner = UUID()
        for number in 1...2 {
            let row = PendingScrobbleStop(entry: event(.stop, owner, episode: number).entry,
                percent: 25, profileID: owner, provider: .simkl, deliveryID: UUID(), grant: "current")
            PendingScrobbleStopStore.saveDelivery(row, in: root)
        }
        let runtime = TrackingScrobbleRuntime(directory: root,
            grant: { _, _ in "current" }, send: { _ in XCTFail("No network work on shutdown") })
        runtime.start()
        runtime.discard(profileID: owner, entryKey: event(.stop, owner, episode: 1).entry.id)
        runtime.terminate()
        XCTAssertEqual(PendingScrobbleStopStore.loadAll(in: root).map(\.entry.episode), [2])
        await runtime.waitUntilIdle()
    }

    func testRemovedProfileRejectsLateFirstFrameAndAlreadyCapturedRecipients() async throws {
        let root = try directory()
        let profile = UUID()
        let runtime = TrackingScrobbleRuntime(directory: root,
            grant: { _, provider in provider == .trakt ? "still-present" : nil },
            send: { _ in XCTFail("No tracker writes after removal") })
        let captured = runtime.targets(for: profile)
        XCTAssertEqual(captured.count, 1)
        runtime.start()
        runtime.profileRemoved(profile)
        runtime.profileRemoved(profile)
        runtime.submit(event(.start, profile))
        runtime.submit(event(.stop, profile), to: captured)
        await runtime.waitUntilIdle()
        XCTAssertTrue(runtime.targets(for: profile).isEmpty)
        XCTAssertTrue(PendingScrobbleStopStore.loadAll(in: root).isEmpty)
    }

    func testDeletedProfileDisconnectedProviderAndReplacedAccountNeverReplay() async throws {
        let root = try directory()
        let owner = UUID(), deleted = UUID()
        for (profile, provider) in [(owner, TrackingProviderId.trakt), (owner, .simkl), (deleted, .mdblist)] {
            let row = PendingScrobbleStop(entry: event(.stop, profile).entry, percent: 25,
                profileID: profile, provider: provider, deliveryID: UUID(), grant: "previous")
            PendingScrobbleStopStore.saveDelivery(row, in: root)
        }
        let runtime = TrackingScrobbleRuntime(directory: root,
            grant: { profile, provider in
                guard profile != deleted, provider != .trakt else { return nil }
                return "replacement"
            }, send: { _ in XCTFail("A stale login must never receive a stop") })
        runtime.start()
        await runtime.waitUntilIdle()
        XCTAssertTrue(PendingScrobbleStopStore.loadAll(in: root).isEmpty)
    }

    func testSameProfileLoginReplacementDuringSleepInvalidatesRetryAndFutureSessionEvents() async throws {
        let root = try directory()
        let profile = UUID()
        var grant = "initial"
        var sent: [ScrobbleRequest] = []
        let runtime = TrackingScrobbleRuntime(directory: root,
            grant: { _, provider in provider == .mdblist ? grant : nil },
            send: { request in
                sent.append(request)
                if request.action == .stop { throw TrackingError.rateLimited(retryAfter: 2) }
            }, now: { Date(timeIntervalSince1970: 100) }, sleep: { delay in
                XCTAssertEqual(delay, 30)
                grant = "replacement"
            })
        let session = PlaybackScrobbleSession(
            identity: PlaybackIdentity(itemID: "tt1234567", mediaType: .movie, title: "Fixture", resumeSeconds: 0),
            profileID: profile, runtime: runtime, record: { _, _ in })
        session.ready(position: 1, duration: 240, paused: false)
        runtime.submit(event(.stop, profile, episode: 1))
        await runtime.waitUntilIdle()
        session.pauseChanged(true, duration: 240)
        session.stop(duration: 240, isEnded: false)
        await runtime.waitUntilIdle()
        XCTAssertEqual(sent.map(\.action), [.start, .stop])
        XCTAssertEqual(sent.map(\.target.grant), ["initial", "initial"])
        XCTAssertTrue(PendingScrobbleStopStore.loadAll(in: root).isEmpty)
    }

    func testHistoryDeletionCannotBeUndoneByLatePauseOrTeardown() async throws {
        let root = try directory()
        let owner = UUID()
        let runtime = TrackingScrobbleRuntime(directory: root,
            grant: { _, provider in provider == .simkl ? "valid" : nil },
            send: { _ in XCTFail("No deleted work should leave the queue") })
        let identity = PlaybackIdentity(itemID: "tt1234567", mediaType: .movie, title: "Fixture", resumeSeconds: 0)
        var recorded: [Double] = []
        let session = PlaybackScrobbleSession(identity: identity, profileID: owner, runtime: runtime,
            record: { row, _ in recorded.append(row.positionSeconds) })
        session.ready(position: 20, duration: 240, paused: false)
        runtime.discard(profileID: owner, entryKey: identity.key)
        session.observePosition(30)
        session.pauseChanged(true, duration: 240)
        session.flush(duration: 240, isEnded: false)
        session.stop(duration: 240, isEnded: false)
        await runtime.waitUntilIdle()
        XCTAssertEqual(recorded, [20])
        XCTAssertTrue(PendingScrobbleStopStore.loadAll(in: root).isEmpty)
    }

    func testTerminationFlushesTheFinalPositionBeforeRequestsCanRun() async throws {
        let root = try directory()
        let profile = UUID()
        let runtime = TrackingScrobbleRuntime(directory: root,
            grant: { _, provider in provider == .simkl ? "bound" : nil },
            send: { _ in XCTFail("Termination must not wait for the network") })
        let session = PlaybackScrobbleSession(
            identity: PlaybackIdentity(itemID: "tt1234567", mediaType: .movie, title: "Fixture", resumeSeconds: 0),
            profileID: profile, runtime: runtime, record: { _, _ in })
        session.ready(position: 10, duration: 200, paused: false)
        session.observePosition(72)
        session.flush(duration: 240, isEnded: false)
        runtime.terminate()
        runtime.terminate()
        let pending = PendingScrobbleStopStore.loadAll(in: root)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.entry.positionSeconds, 72)
        XCTAssertEqual(pending.first?.percent, 30)
        XCTAssertEqual(pending.first?.profileID, profile)
        XCTAssertEqual(pending.first?.provider, .simkl)
        await runtime.waitUntilIdle()
    }
}
