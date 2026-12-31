import Foundation
import XCTest
@testable import Fastio

@MainActor
final class Wave8PreheatContinuityTests: XCTestCase {
    private typealias Scope = PlaybackSourceAttempt.Scope

    /// Real slots, with an in-memory link lookup, daemon and controllable delays.
    @MainActor
    private final class Fixture {
        var scope = Scope(profile: UUID(), account: nil, resolverAccount: "offline")
        var enabled = true
        var playing = false
        var homeVisible = true
        var cached = true
        var accept = true
        var sent: [PlaybackWarmTarget] = []
        var discarded: [String] = []
        var lookedUp: [String] = []
        var homeSlots: [PlaybackWarmSlot] = []
        var sendGate: AsyncStream<Void>?
        var discardGate: AsyncStream<Void>?
        var lookupGate: AsyncStream<Void>?
        var clock = ContinuousClock.now
        var delays: [Duration] = []
        private var timers: [(ContinuousClock.Instant, AsyncStream<Void>.Continuation)] = []

        func advance(_ seconds: Int) {
            clock += .seconds(seconds)
            let due = timers.filter { $0.0 <= clock }
            timers.removeAll { $0.0 <= clock }
            for (_, timer) in due { timer.finish() }
        }

        private func pause(_ delay: Duration) async throws {
            let gate = AsyncStream<Void>.makeStream()
            timers.append((clock + delay, gate.continuation))
            delays.append(delay)
            for await _ in gate.stream { break }
            try Task.checkCancellation()
        }

        func target(_ row: WatchHistoryEntry, file: Int? = nil, resume: Bool = false) -> PlaybackWarmTarget {
            let key = String(repeating: "a", count: 40) + "/\(file ?? Int(row.itemID) ?? 7)/900"
            return PlaybackWarmTarget(kind: resume ? .resume(bytes: 2 * 1024 * 1024) : .details,
                scope: scope, key: key, url: "https://media.invalid/\(row.id)", at: row.positionSeconds,
                durationSeconds: row.durationSeconds, sizeBytes: 900, playbackKey: row.id)
        }

        func slot() -> PlaybackWarmSlot {
            PlaybackWarmSlot(send: { [weak self] target, _ in
                guard let self else { return false }
                self.sent.append(target)
                if let gate = self.sendGate { for await _ in gate { break } }
                return self.accept
            }, discard: { [weak self] key, _ in
                await self?.discard(key)
            })
        }

        private func discard(_ key: String) async {
            discarded.append(key)
            if let gate = discardGate { for await _ in gate { break } }
        }

        func makeHome() -> ContinueWatchingPrefetcher {
            ContinueWatchingPrefetcher(currentScope: { self.scope },
                enabled: { self.enabled && !self.playing }, homeIdle: { self.homeVisible },
                now: { self.clock }, pause: { try await self.pause($0) },
                resolve: { row, _ in
                    self.lookedUp.append(row.id)
                    if let gate = self.lookupGate { for await _ in gate { break } }
                    return self.cached ? self.target(row, resume: true) : nil
                }, makeSlot: {
                    let slot = self.slot()
                    self.homeSlots.append(slot)
                    return slot
                })
        }
    }

    private func row(_ id: String, episode: Int? = nil, position: Double = 120,
                     video: String? = nil) -> WatchHistoryEntry {
        let season: Int? = episode == nil ? nil : 1
        return WatchHistoryEntry(id: WatchHistory.key(itemID: id, season: season, episode: episode),
            itemID: id, mediaType: episode == nil ? "movie" : "series", title: id,
            positionSeconds: position, durationSeconds: 1_000, season: season, episode: episode,
            sourceVideoID: video)
    }

    private enum Failure: Error { case deadline }

    /// The wall clock only guards against deadlock. All time under test is virtual.
    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw Failure.deadline }
            await Task.yield()
        }
    }

    private func settle() async {
        for _ in 0..<3 { await Task { @MainActor in }.value }
    }

    private func prepareHome(_ home: ContinueWatchingPrefetcher, _ fixture: Fixture) async throws {
        let first = row("1"), second = row("2")
        home.prefetch([first])
        try await waitUntil { fixture.homeSlots.first?.holdsAdmission(for: fixture.target(first, resume: true)) == true }
        home.prefetch([first, second, row("3")])
        try await waitUntil { fixture.homeSlots.last?.holdsAdmission(for: fixture.target(second, resume: true)) == true }
        XCTAssertEqual(fixture.sent.compactMap(\.playbackKey), ["1", "2"])
    }

    func testDetailsRetainsAdmittedMovieThroughPlaybackHandoff() async throws {
        let f = Fixture()
        f.scope = .current
        let slot = f.slot(), movie = row("tmdb:12")
        let warmer = PlaybackWarmer(slot: slot, home: f.makeHome())
        let target = f.target(movie)
        warmer.submit(target)
        try await waitUntil { warmer.metrics.admitted == 1 }
        warmer.detailsOpened(movie.mediaItem)
        XCTAssertEqual(warmer.activeDetailsItem, movie.mediaItem)
        XCTAssertTrue(slot.holdsAdmission(for: target))
        warmer.submit(target)
        XCTAssertEqual(warmer.metrics.skipped[.recent], 1)
        warmer.selecting(movie.id)
        warmer.stopBrowsing(keeping: target)
        await settle()
        XCTAssertEqual(f.sent, [target])
        XCTAssertTrue(f.discarded.isEmpty)
    }

    func testDetailsRetainsPendingNamespacedEpisodeWithoutAnotherSend() async throws {
        let f = Fixture()
        f.scope = .current
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        f.sendGate = gate.stream
        let slot = f.slot(), episode = row("tmdb:12", episode: 3)
        let warmer = PlaybackWarmer(slot: slot, home: f.makeHome())
        let target = f.target(episode)
        warmer.submit(target)
        try await waitUntil { f.sent.count == 1 }
        warmer.detailsOpened(episode.mediaItem)
        warmer.submit(target)
        XCTAssertEqual(warmer.metrics.skipped[.duplicate], 1)
        XCTAssertNil(warmer.metrics.skipped[.cancelled])
        gate.continuation.finish()
        try await waitUntil { warmer.metrics.admitted == 1 }
        XCTAssertTrue(slot.holdsAdmission(for: target))
        XCTAssertEqual(warmer.metrics.attempted, 1)
        XCTAssertEqual(f.sent, [target])
        XCTAssertTrue(f.discarded.isEmpty)
        slot.handOff()
    }

    func testDetailsDiscardsDifferentTitleAmbiguousPrefixAndStaleScope() async throws {
        let show = row("tmdb:12", episode: 3)
        for (key, stale) in [("tmdb:123:1:3", false), ("tmdb:12:other:1:3", false),
                             ("tmdb:12:1", false), (show.id, true)] {
            let f = Fixture()
            if !stale { f.scope = .current }
            let slot = f.slot()
            let warmer = PlaybackWarmer(slot: slot, home: f.makeHome())
            var target = f.target(show)
            target.playbackKey = key
            warmer.submit(target)
            try await waitUntil { warmer.metrics.admitted == 1 }
            warmer.detailsOpened(show.mediaItem)
            XCTAssertNil(slot.activeKey, key)
            warmer.detailsClosed()
            try await waitUntil { f.discarded.count == 1 }
            XCTAssertEqual(f.discarded, [target.key])
        }
    }

    func testHomeRefillsOnlyTheEvictedRowAfterDiscardAtMostOncePerMinute() async throws {
        let f = Fixture(), third = row("3"), fourth = row("4")
        let home = f.makeHome(), slot = f.slot()
        let warmer = PlaybackWarmer(slot: slot, home: home)
        defer { home.cancel(); slot.cancel() }
        try await prepareHome(home, f)
        warmer.submit(f.target(third))
        try await waitUntil { f.delays == [.seconds(600)] }
        home.prefetch([row("2"), row("1"), third])
        XCTAssertEqual(f.lookedUp, ["1", "2"])
        warmer.stopBrowsing()
        try await waitUntil { f.delays.last == .seconds(2) }
        XCTAssertEqual(f.discarded, [f.target(third).key])
        f.advance(2)
        try await waitUntil {
            f.sent.count == 4 && f.homeSlots[0].holdsAdmission(for: f.target(self.row("1"), resume: true))
        }
        XCTAssertEqual(f.sent.compactMap(\.playbackKey), ["1", "2", "3", "1"])
        XCTAssertEqual(f.lookedUp, ["1", "2", "1"])
        XCTAssertEqual(f.delays.count, 2, "A refill cannot schedule another refill")

        warmer.submit(f.target(fourth))
        try await waitUntil { f.delays.count == 3 }
        warmer.stopBrowsing()
        try await waitUntil { f.delays.last == .seconds(60) }
        f.advance(59)
        await settle()
        XCTAssertEqual(f.sent.count, 5)
        f.advance(1)
        try await waitUntil { f.sent.count == 6 }
        XCTAssertEqual(f.sent.compactMap(\.playbackKey), ["1", "2", "3", "1", "4", "2"])
        XCTAssertEqual(f.discarded, [f.target(third).key, f.target(fourth).key])
        XCTAssertEqual(f.delays.count, 4)
    }

    func testIdleExpiryRechecksTheCacheAndPreservesTheThirdTitleOnAMiss() async throws {
        let f = Fixture()
        let home = f.makeHome(), slot = f.slot()
        let warmer = PlaybackWarmer(slot: slot, home: home)
        defer { home.cancel(); slot.cancel() }
        try await prepareHome(home, f)
        let external = f.target(row("3"))
        warmer.submit(external)
        try await waitUntil { f.delays.count == 1 }
        f.advance(599)
        await settle()
        XCTAssertTrue(slot.holdsAdmission(for: external))
        f.cached = false
        f.advance(1)
        try await waitUntil { f.lookedUp.count == 3 }
        f.advance(600)
        await settle()
        XCTAssertEqual(f.lookedUp, ["1", "2", "1"])
        XCTAssertEqual(f.sent.count, 3)
        XCTAssertTrue(f.discarded.isEmpty)
        XCTAssertTrue(slot.holdsAdmission(for: external))
    }

    func testIdleExpiryWaitsForTheThirdTitleToBeDiscardedBeforeRefill() async throws {
        let f = Fixture()
        let home = f.makeHome(), slot = f.slot()
        let warmer = PlaybackWarmer(slot: slot, home: home)
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish(); home.cancel(); slot.cancel() }
        try await prepareHome(home, f)
        f.discardGate = gate.stream
        let external = f.target(row("3"))
        warmer.submit(external)
        try await waitUntil { f.delays.count == 1 }
        f.advance(600)
        try await waitUntil { f.discarded == [external.key] }
        XCTAssertEqual(f.sent.count, 3)
        gate.continuation.finish()
        try await waitUntil { f.sent.count == 4 }
        XCTAssertEqual(f.sent.compactMap(\.playbackKey), ["1", "2", "3", "1"])
        XCTAssertEqual(f.delays.count, 1)
    }

    func testDetailsAdoptsTheEpisodeBeforeHomeCanExpireIt() async throws {
        let f = Fixture()
        f.scope = .current
        let home = f.makeHome(), slot = f.slot()
        let warmer = PlaybackWarmer(slot: slot, home: home)
        defer { home.cancel(); slot.handOff() }
        try await prepareHome(home, f)
        let episode = row("tmdb:12", episode: 3)
        let external = f.target(episode)
        warmer.submit(external)
        try await waitUntil { f.delays.count == 1 }
        warmer.detailsOpened(episode.mediaItem)
        try await waitUntil { f.discarded.count == 2 }
        f.advance(602)
        await settle()
        XCTAssertTrue(slot.holdsAdmission(for: external))
        XCTAssertFalse(f.discarded.contains(external.key))
        XCTAssertEqual(f.sent.count, 3)
        XCTAssertEqual(f.lookedUp, ["1", "2"])
    }

    func testRefillWithdrawsOnPlaybackDisableNavigationAndScopeChange() async throws {
        enum Change: CaseIterable { case playing, disabled, away, scope, cancelled, selecting }
        for change in Change.allCases {
            let f = Fixture()
            let home = f.makeHome(), slot = f.slot()
            let warmer = PlaybackWarmer(slot: slot, home: home)
            defer { home.cancel(); slot.cancel() }
            try await prepareHome(home, f)
            warmer.submit(f.target(row("3")))
            try await waitUntil { f.delays.count == 1 }
            warmer.stopBrowsing()
            try await waitUntil { f.delays.last == .seconds(2) }
            switch change {
            case .playing: f.playing = true
            case .disabled: f.enabled = false
            case .away: f.homeVisible = false
            case .scope: f.scope = Scope(profile: UUID(), account: nil, resolverAccount: "other")
            case .cancelled: home.prefetch([])
            case .selecting: home.selecting("1")
            }
            f.advance(2)
            await settle()
            XCTAssertEqual(f.lookedUp, ["1", "2"], "\(change)")
            XCTAssertEqual(f.sent.count, 3, "\(change)")
        }
    }

    func testNoRefillForSharedBytesOrRejectedExternalWarm() async throws {
        let f = Fixture()
        let home = f.makeHome(), slot = f.slot()
        let warmer = PlaybackWarmer(slot: slot, home: home)
        defer { home.cancel(); slot.cancel() }
        try await prepareHome(home, f)
        warmer.submit(f.target(row("3"), file: 1))
        try await waitUntil { warmer.metrics.admitted == 1 }
        warmer.stopBrowsing()
        f.accept = false
        warmer.submit(f.target(row("4")))
        try await waitUntil { warmer.metrics.rejected[.daemon] == 1 }
        await settle()
        XCTAssertTrue(f.delays.isEmpty)
        XCTAssertEqual(f.lookedUp, ["1", "2"])
    }

    func testSelectingDuringAnOutstandingDiscardCancelsItsRefill() async throws {
        let f = Fixture()
        let home = f.makeHome(), slot = f.slot()
        let warmer = PlaybackWarmer(slot: slot, home: home)
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish(); home.cancel(); slot.cancel() }
        try await prepareHome(home, f)
        f.discardGate = gate.stream
        warmer.submit(f.target(row("3")))
        try await waitUntil { f.delays.count == 1 }
        warmer.stopBrowsing()
        try await waitUntil { f.discarded.count == 1 }
        home.selecting("1")
        gate.continuation.finish()
        await settle()
        XCTAssertEqual(f.delays.count, 1)
        XCTAssertEqual(f.lookedUp, ["1", "2"])
    }

    func testLateRefillCannotEvictANewerExternalWarm() async throws {
        let f = Fixture()
        let home = f.makeHome(), slot = f.slot()
        let warmer = PlaybackWarmer(slot: slot, home: home)
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish(); home.cancel(); slot.cancel() }
        try await prepareHome(home, f)
        warmer.submit(f.target(row("3")))
        try await waitUntil { f.delays.count == 1 }
        warmer.stopBrowsing()
        try await waitUntil { f.delays.last == .seconds(2) }
        f.lookupGate = gate.stream
        f.advance(2)
        try await waitUntil { f.lookedUp.count == 3 }
        let newer = f.target(row("4"))
        warmer.submit(newer)
        try await waitUntil { warmer.metrics.admitted == 2 }
        gate.continuation.finish()
        await settle()
        XCTAssertTrue(slot.holdsAdmission(for: newer))
        XCTAssertEqual(f.sent.compactMap(\.playbackKey), ["1", "2", "3", "4"])
    }

    func testEpisodeCardOnlyTargetsTheNewestUnfinishedExactVideo() {
        let scope = Fixture().scope
        let newest = row("show", episode: 3, video: "addon-video"), older = row("show", episode: 2)
        func card(_ entry: WatchHistoryEntry, _ history: [WatchHistoryEntry],
                  watched: Bool = false, mode: StreamAutoplayMode = .firstStream) -> ControlPreheat? {
            let video = Video(id: entry.sourceVideoID ?? entry.id, season: entry.season, episode: entry.episode)
            return ControlPreheat.episodeCard(video, showID: entry.itemID, progress: entry.progress,
                watched: watched, autoplay: mode, history: history, scope: scope)
        }
        let collision = row("other", episode: 3, video: "addon-video")
        XCTAssertEqual(card(newest, [collision, newest, older])?.id, "resume/episode-card/show:1:3")
        XCTAssertNil(card(newest, [collision, older]))
        XCTAssertNotNil(card(older, [older]))
        XCTAssertNil(card(older, [newest, older]))
        XCTAssertNil(card(older, [row("show", episode: 3, position: 950), older]))
        XCTAssertNil(card(row("show", episode: 3), [newest]))
        XCTAssertNil(card(newest, [newest], watched: true))
        XCTAssertNil(card(newest, [newest], mode: .manual))
        XCTAssertNil(card(newest, Array(repeating: row("other"), count: ControlPreheat.recentRows) + [newest]))
    }

    func testGalleryAndDiscoverRespectPrefetchPickerAndShuffle() {
        let scope = Fixture().scope
        let rows = [row("1"), row("2", episode: 3), row("3")]
        func hero(_ item: MediaItem, gallery: Bool = true, enabled: Bool = true, shuffle: Bool = false,
                  mode: StreamAutoplayMode = .firstStream) -> ControlPreheat? {
            ControlPreheat.hero(item, history: rows, shelf: gallery ? rows : [], enabled: enabled, shuffle: shuffle,
                autoplay: mode, on: gallery ? "home-gallery" : "discover-hero", scope: scope)
        }
        for entry in rows.prefix(2) {
            guard case let .poster(item, diskOnly)? = hero(entry.mediaItem)?.destination else {
                return XCTFail("A leading Home row must stay read-only")
            }
            XCTAssertEqual(item.id, entry.itemID)
            XCTAssertFalse(diskOnly)
        }
        XCTAssertEqual(hero(rows[2].mediaItem)?.id, "resume/home-gallery/movie/3")
        XCTAssertEqual(hero(rows[1].mediaItem, gallery: false, mode: .manual)?.id, "resume/discover-hero/series/2")
        let movie = row("4").mediaItem
        XCTAssertEqual(hero(movie, gallery: false)?.id, "play/discover-hero/movie/4")
        XCTAssertEqual(hero(movie, gallery: false, mode: .manual)?.id, "details/discover-hero/movie/4")
        XCTAssertEqual(hero(row("5", episode: 1).mediaItem)?.id, "details/home-gallery/series/5")
        XCTAssertNil(hero(movie, enabled: false))
        XCTAssertNil(hero(rows[1].mediaItem, gallery: false, shuffle: true))
    }

    func testSplitButtonResumesDirectlyButNeverWarmsDisabledShuffleOrManualPlay() {
        let movie = row("1").mediaItem, show = row("2", episode: 3).mediaItem
        let scope = Fixture().scope
        func split(_ item: MediaItem?, resume: Bool = false, enabled: Bool = true, shuffle: Bool = false,
                   mode: StreamAutoplayMode = .firstStream, bar: Bool = false) -> ControlPreheat? {
            ControlPreheat.splitButton(item, resumes: resume, enabled: enabled, shuffle: shuffle,
                autoplay: mode, bar: bar, scope: scope)
        }
        XCTAssertEqual(split(movie)?.id, "play/details-split/movie/1")
        XCTAssertEqual(split(show, resume: true, mode: .manual, bar: true)?.id, "resume/details-bar/series/2")
        XCTAssertNil(split(nil))
        XCTAssertNil(split(movie, enabled: false))
        XCTAssertNil(split(movie, mode: .manual))
        var selection = StreamSelectionSettings()
        selection.autoplayMode = .regexMatch
        selection.autoplayRegex = "("
        XCTAssertNil(split(movie, mode: selection.preheatAutoplayMode))
        XCTAssertNil(split(show))
        XCTAssertNil(split(show, resume: true, shuffle: true))
    }
}
