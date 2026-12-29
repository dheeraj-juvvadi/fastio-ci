import Darwin
import Foundation
import XCTest
@testable import Fastio

/// Intentionally ignores cancellation. A superseded operation may complete
/// late, so tests can prove that its completion cannot replace newer work.
private actor PlaybackStartupGate {
    private var opened = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var arrivals = 0

    func enter() async {
        arrivals += 1
        if !opened { await withCheckedContinuation { waiting.append($0) } }
    }

    func release() {
        opened = true
        for waiter in waiting { waiter.resume() }
        waiting.removeAll()
    }
}

private actor PlaybackWarmLog {
    private(set) var requests: [PlaybackWarmTarget] = []
    private(set) var cancelled: [String] = []
    private(set) var discarded: [String] = []
    private(set) var firstReady: ZeroWaitPlan.Ready?

    func send(_ target: PlaybackWarmTarget, block: Bool = false) async -> Bool {
        requests.append(target)
        if block {
            do { try await Task.sleep(for: .seconds(30)) }
            catch { cancelled.append(target.key); return false }
        }
        return true
    }

    func discard(_ key: String) { discarded.append(key) }
    func ready(_ value: ZeroWaitPlan.Ready) { firstReady = value }
}

private actor PlaybackMintFixture: DebridProvider {
    nonisolated let id = "offline"
    nonisolated let displayName = "Offline"
    private let checks: PlaybackStartupGate?
    private let mint: PlaybackStartupGate?
    private let blockedFile: Int?
    private(set) var added = 0
    private(set) var downloads: [Int] = []

    init(checks: PlaybackStartupGate? = nil, mint: PlaybackStartupGate? = nil, blockedFile: Int? = nil) {
        self.checks = checks
        self.mint = mint
        self.blockedFile = blockedFile
    }

    func validateCredentials() async throws -> DebridAccount { DebridAccount() }
    func listTorrents() async throws -> [DebridTorrent] { [] }
    func checkCached(hashes: [String]) async throws -> [String: Bool] {
        await checks?.enter()
        return Dictionary(uniqueKeysWithValues: hashes.map { ($0, true) })
    }

    func addMagnet(_ magnet: String, name: String?) async throws -> DebridTorrent {
        added += 1
        return DebridTorrent(id: "pack", name: "Fixture", hash: nil, status: .queued,
                             files: [DebridFile(id: 1, name: "Movie.mkv", sizeBytes: 123)])
    }

    func requestDownloadURL(torrentID: String, fileID: Int?) async throws -> URL {
        guard let fileID, let url = URL(string: "https://media.invalid/\(torrentID)/\(fileID)") else {
            throw DebridError.emptyResponse
        }
        downloads.append(fileID)
        if blockedFile == fileID { await mint?.enter() }
        return url
    }
}

@MainActor
final class PlaybackQuickStartSpeedTests: XCTestCase {
    private enum Failure: Error { case deadline, socket }
    private let fixtureHash = String(repeating: "a", count: 40)
    private let scope = PlaybackSourceAttempt.Scope(profile: UUID(), account: "test", resolverAccount: "offline")

    /// These are ordering tests. The deadline only prevents a deadlock from
    /// hanging CI, and no assertion depends on machine speed.
    private func waitUntil(_ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw Failure.deadline }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func withFixture(_ body: @MainActor (URL, Profile, InstalledAddon) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fastio-quick-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let oldFolder = StoreLocation.overrideDirectory
        let oldCache = ResponseCache.diskDirectoryOverride
        let oldSession = HTTP.sessionOverride
        StoreLocation.overrideDirectory = folder
        ResponseCache.diskDirectoryOverride = folder
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        HTTP.sessionOverride = session
        StubURLProtocol.install { _ in .init(status: 500) }
        let settings = Settings.shared
        let oldProfiles = settings.profiles, oldData = settings.perProfile, oldID = settings.activeProfileID
        let oldSessionID = settings.sessionProfileID
        let oldPlayback = settings.playback, oldDebrid = settings.debrid
        let lifetime = DebridLinkCache.linkLifetime
        defer {
            settings.profiles = oldProfiles
            settings.perProfile = oldData
            if let oldID { settings.activateProfile(id: oldID) }
            else { settings.activeProfileID = nil }
            if oldSessionID == nil { settings.clearProfileSession() }
            settings.playback = oldPlayback
            settings.debrid = oldDebrid
            settings.flushPersistence()
            PersistenceWriter.shared.perform {}
            DebridLinkCache.linkLifetime = lifetime
            StubURLProtocol.uninstall()
            session.invalidateAndCancel()
            HTTP.sessionOverride = oldSession
            ResponseCache.diskDirectoryOverride = oldCache
            StoreLocation.overrideDirectory = oldFolder
            try? FileManager.default.removeItem(at: folder)
        }
        let profile = Profile(name: "Quick start")
        let addon = InstalledAddon(name: "Fixture", manifestURL: "https://\(UUID()).invalid/manifest.json")
        settings.profiles = [profile]
        settings.perProfile = [profile.id.uuidString: ProfileData(addons: [addon])]
        settings.activateProfile(id: profile.id)
        var playback = PlaybackSettings()
        playback.embeddedPlayerEnabled = true
        playback.externalPlayerEnabled = false
        playback.preloadNextEpisodeSources = true
        playback.autoplayNextEpisode = true
        settings.playback = playback
        settings.debrid = DebridSettings()
        settings.streamSelection = StreamSelectionSettings()
        DebridLinkCache.linkLifetime = 8100
        try await body(folder, profile, addon)
    }

    private func player(warmer: WarmPlayer? = nil) -> PlayerBridge {
        PlayerBridge(sessionHooks: PlaybackTestHooks(events: AsyncStream { $0.finish() }), warmPlayer: warmer)
    }

    private func movie(_ id: String) -> WatchHistoryEntry {
        WatchHistoryEntry(id: id, itemID: id, mediaType: "movie", title: id,
                          positionSeconds: 417.25, durationSeconds: 2400)
    }

    private func source(for entry: WatchHistoryEntry, addon: InstalledAddon) -> RememberedStreamSource {
        RememberedStreamSource(itemID: entry.itemID, mediaType: entry.mediaType,
            season: entry.season, episode: entry.episode, addonID: addon.id, addonManifest: addon.manifestURL,
            addonName: addon.name, stream: Fastio.Stream(url: "https://media.invalid/\(entry.id)"),
            rememberedAt: Date(), linkAt: Date())
    }

    private func target(_ name: String) -> PlaybackWarmTarget {
        PlaybackWarmTarget(kind: .details, scope: scope, key: name, url: "https://media.invalid/\(name)")
    }

    func testResumeOverlapsDaemonConnectionAndDuplicatePrepareDoesNotBlockPlay() async throws {
        try await withFixture { _, _, addon in
            let connection = PlaybackStartupGate(), lookup = PlaybackStartupGate()
            let warmer = WarmPlayer { await connection.enter() }
            let player = self.player(warmer: warmer)
            defer {
                player.stop()
                warmer.shutdown()
                Task { await connection.release(); await lookup.release() }
            }
            let entry = movie("resume")
            let saved = source(for: entry, addon: addon)
            let coordinator = ResumePlaybackCoordinator(player: player, readSource: { _, _, _ in
                await lookup.enter()
                return saved
            })
            coordinator.play(entry, startOver: false, item: entry.mediaItem) { XCTFail("Unexpected source picker") }
            try await waitUntil { await connection.arrivals == 1 }
            try await waitUntil { await lookup.arrivals == 1 }
            for _ in 0..<20 { warmer.prepare() }
            await lookup.release()
            try await waitUntil { player.state == .buffering }
            XCTAssertEqual(player.nowPlaying?.resumeSeconds, entry.positionSeconds)
            let connections = await connection.arrivals
            XCTAssertEqual(connections, 1)
            XCTAssertTrue(StubURLProtocol.requests.isEmpty)
        }
    }

    func testNewPlayGenerationInvalidatesBothSuccessfulAndMissingLateResumes() async throws {
        try await withFixture { _, _, addon in
            for missing in [true, false] {
                let gate = PlaybackStartupGate()
                let player = self.player()
                defer { player.stop(); Task { await gate.release() } }
                let entry = movie("stale")
                let saved = source(for: entry, addon: addon)
                let coordinator = ResumePlaybackCoordinator(player: player, readSource: { _, _, _ in
                    await gate.enter()
                    return missing ? nil : saved
                })
                var prompts = 0
                coordinator.play(entry, startOver: false, item: entry.mediaItem) { prompts += 1 }
                try await waitUntil { await gate.arrivals == 1 }
                player.play(stream: .init(url: "https://media.invalid/current"), title: "Current",
                            itemID: "current", mediaType: .movie, startFromBeginning: true)
                let active = player.playGeneration
                await gate.release()
                try await waitUntil { coordinator.startingKey == nil }
                XCTAssertEqual(player.playGeneration, active)
                XCTAssertEqual(player.nowPlaying?.itemID, "current")
                XCTAssertEqual(prompts, 0)
            }
        }
    }

    func testAccountChangeAwayAndBackCancelsAReadBeforeAnyHandoff() async throws {
        try await withFixture { _, _, addon in
            let gate = PlaybackStartupGate()
            let bridge = player()
            defer { bridge.stop(); Task { await gate.release() } }
            let entry = movie("old-account")
            let remembered = source(for: entry, addon: addon)
            let coordinator = ResumePlaybackCoordinator(player: bridge, readSource: { _, _, _ in
                await gate.enter()
                return remembered
            })
            coordinator.play(entry, startOver: false, item: entry.mediaItem) { XCTFail("Stale resume prompted") }
            try await waitUntil { await gate.arrivals == 1 }
            let before = PlaybackSourceAttempt.Scope.current
            let original = Settings.shared.debrid
            Settings.shared.debrid = DebridSettings(enabled: true, torboxAPIKey: "different")
            Settings.shared.debrid = original
            XCTAssertEqual(PlaybackSourceAttempt.Scope.current, before)
            XCTAssertNil(coordinator.startingKey)
            await gate.release()
            await Task.yield()
            XCTAssertEqual(bridge.state, .idle)
            XCTAssertNil(bridge.nowPlaying)
        }
    }

    func testCachedResumeHandsOffTheSameFileAndLeavesHistoryUntouchedUntilConfirmation() async throws {
        try await withFixture { directory, profile, addon in
            Settings.shared.debrid = DebridSettings(enabled: true, torboxAPIKey: "fixture-\(UUID())")
            let owner = PlaybackSourceAttempt.Scope.current
            let item = MediaItem(id: "show", type: .series, name: "Show")
            let video = Video(id: "opaque-episode", season: 1, episode: 2)
            let entry = WatchHistoryEntry(id: "show:1:2", itemID: "show", mediaType: "series", title: "Show",
                positionSeconds: 1442.75, durationSeconds: 1800, season: 1, episode: 2)
            let memory = StreamSourceMemory(directory: directory)
            let cache = DebridLinkCache()
            var hints = BehaviorHints()
            hints.filename = "Show.S01E02.mkv"
            let row = ScoredStream(stream: .init(infoHash: fixtureHash, name: "Show 3.2 GB", behaviorHints: hints),
                                    addonName: addon.name, addonLogo: nil, addonBase: addon.manifestURL, addonID: addon.id)
            await memory.remember(row, item: item, video: video, profileID: profile.id)
            let file = directory.appendingPathComponent("profiles/\(profile.id.uuidString)/stream-sources.json")
            let original = try Data(contentsOf: file)
            let key = DebridResolveKey.make(hash: fixtureHash, fileIdx: nil, season: 1, episode: 2, account: owner.resolverAccount)
            let link = DebridLinkEntry(torrentID: "pack", fileID: 8, url: "https://media.invalid/e2",
                                        mintedAt: Date(), playbackKey: entry.id, sizeBytes: 987_654_321)
            await cache.store(link, for: key)
            let warm = await ResumePlaybackCoordinator.resumeWarm(for: entry, scope: owner, memory: memory, cache: cache)
            XCTAssertEqual(warm?.key, "\(fixtureHash)/-/987654321")
            XCTAssertEqual(warm?.at, entry.positionSeconds)
            XCTAssertEqual(warm?.url, link.url)
            let bridge = player()
            defer { bridge.stop() }
            let coordinator = ResumePlaybackCoordinator(player: bridge, linkCache: cache, memory: memory)
            for restart in [false, true] {
                coordinator.play(entry, startOver: restart, item: item) { XCTFail("Fresh cache hit opened the picker") }
                try await waitUntil { coordinator.startingKey == nil }
                let session = try XCTUnwrap(bridge.activeSessionForTesting as? EmbeddedPlaybackSession)
                XCTAssertEqual(session.identity.resumeSeconds, restart ? 0 : entry.positionSeconds)
                XCTAssertEqual(session.identity.cacheKey, warm?.key)
                XCTAssertEqual(session.identity.debridLinkKey, key)
                XCTAssertEqual(session.identity.debridFileBytes, link.sizeBytes)
                XCTAssertEqual(session.identity.addonEventID, video.id)
                XCTAssertEqual(try Data(contentsOf: file), original)
            }
            XCTAssertTrue(StubURLProtocol.requests.isEmpty)
        }
    }

    func testPreparedLinkRejectsAnotherEpisodeGenerationProfileOrExpiredURL() async throws {
        try await withFixture { _, _, _ in
            let owner = PlaybackSourceAttempt.Scope.current
            let key = DebridResolveKey.make(hash: fixtureHash, fileIdx: 1, season: 1, episode: 2, account: owner.resolverAccount)
            var link = DebridLinkEntry(torrentID: "pack", fileID: 2, url: "https://media.invalid/e2",
                                       mintedAt: Date(), playbackKey: "show:1:2")
            func matches(_ entry: DebridLinkEntry, playbackKey: String = "show:1:2", generation: UInt64 = 10,
                         scope: PlaybackSourceAttempt.Scope? = nil) -> Bool {
                PlayerBridge.PreparedLink(resolveKey: key, playbackKey: "show:1:2", scope: owner,
                                          generation: 10, entry: entry)
                    .matches(resolveKey: key, playbackKey: playbackKey, scope: scope ?? owner, generation: generation)
            }
            XCTAssertTrue(matches(link))
            XCTAssertFalse(matches(link, generation: 11))
            XCTAssertFalse(matches(link, scope: scope))
            XCTAssertFalse(matches(link, playbackKey: "show:1:3"))
            link.playbackKey = "show:1:1"
            XCTAssertFalse(matches(link))
            link.playbackKey = "show:1:2"
            link.mintedAt = Date().addingTimeInterval(-DebridLinkCache.linkLifetime)
            XCTAssertFalse(matches(link))
        }
    }

    func testDuplicateWarmCoalescesAndReplacementCancelsWithoutWaitingForTheProvider() async throws {
        let log = PlaybackWarmLog()
        let slot = PlaybackWarmSlot(send: { target, _ in await log.send(target, block: true) },
                                    discard: { key, _ in await log.discard(key) })
        defer { slot.cancel() }
        let first = target("one"), second = target("two")
        XCTAssertTrue(slot.start(first))
        for _ in 0..<20 { XCTAssertFalse(slot.start(first)) }
        try await waitUntil { await log.requests.count == 1 }
        XCTAssertTrue(slot.start(second))
        try await waitUntil { await log.cancelled == ["one"] }
        try await waitUntil { await log.discarded == ["one"] }
        try await waitUntil { await log.requests.count == 2 }
        XCTAssertFalse(slot.start(second))
        slot.cancel(keeping: second)
        try await waitUntil { await log.cancelled.count == 2 }
        let dropped = await log.discarded
        XCTAssertEqual(dropped, ["one"], "The click must adopt the parked title")
    }

    func testHomePreparesBothRowsInParallelRetainsUnchangedWorkAndSuppressesLateRows() async throws {
        let gate = PlaybackStartupGate(), log = PlaybackWarmLog()
        let owner = scope
        let home = ContinueWatchingPrefetcher(currentScope: { owner }, enabled: { true },
            resolve: { entry, scope in
                await gate.enter()
                return PlaybackWarmTarget(kind: .resume(bytes: 2 * 1024 * 1024), scope: scope,
                    key: entry.id, url: "https://media.invalid/\(entry.id)", at: entry.positionSeconds)
            }, makeSlot: {
                PlaybackWarmSlot(send: { target, _ in await log.send(target) },
                                 discard: { key, _ in await log.discard(key) })
            })
        defer { home.cancel(); Task { await gate.release() } }
        var a = movie("a")
        let b = movie("b"), c = movie("c")
        home.prefetch([a, b, c])
        try await waitUntil { await gate.arrivals == 2 }
        a.poster = "new-art"
        home.prefetch([b, a, c])
        home.prefetch([a, c, b])
        try await waitUntil { await gate.arrivals == 3 }
        await gate.release()
        try await waitUntil { await log.requests.count == 2 }
        let keys = await log.requests.map(\.key).sorted()
        XCTAssertEqual(keys, ["a", "c"])
        home.prefetch([])
        try await waitUntil { await log.discarded.count == 2 }
        let discarded = await log.discarded.sorted()
        XCTAssertEqual(discarded, ["a", "c"])
    }

    func testHoverABAReleasesReadOnlyReservationAndClickJoinsOnlyTheNewOwner() async throws {
        try await withFixture { _, _, _ in
            let gate = PlaybackStartupGate()
            defer { Task { await gate.release() } }
            let provider = PlaybackMintFixture(checks: gate)
            let cache = DebridLinkCache()
            let resolver = SpeculativeResolver(linkCache: cache)
            let other = String(repeating: "b", count: 40)
            let key = DebridResolveKey.make(hash: fixtureHash, fileIdx: 1, season: nil, episode: nil)
            func hover(_ requestedHash: String) async {
                await resolver.prepare(hash: requestedHash, fileIdx: 1, season: nil, episode: nil, title: "Movie",
                    playbackKey: "movie", budgetKey: "movie", provider: provider)
            }
            await hover(fixtureHash)
            await hover(fixtureHash)
            try await waitUntil { await gate.arrivals == 1 }
            await hover(other)
            try await waitUntil { await gate.arrivals == 2 }
            await hover(fixtureHash)
            try await waitUntil { await gate.arrivals == 3 }
            let click = Task { await resolver.cachedOrPrepared(for: key, playbackKey: "movie") }
            try await waitUntil { await resolver.claimCount(for: key) == 1 }
            await resolver.cancelPending()
            await gate.release()
            let result = await click.value
            XCTAssertEqual(result?.url, "https://media.invalid/pack/1")
            let creates = await provider.added, downloads = await provider.downloads
            XCTAssertEqual(creates, 1)
            XCTAssertEqual(downloads, [1])
            let stale = await cache.entry(for: DebridResolveKey.make(hash: other, fileIdx: 1, season: nil, episode: nil))
            XCTAssertNil(stale)
        }
    }

    func testConcurrentKnownRefreshConsumesOneSlotAndSurvivesNavigation() async throws {
        try await withFixture { _, _, _ in
            let gate = PlaybackStartupGate()
            defer { Task { await gate.release() } }
            let provider = PlaybackMintFixture(mint: gate, blockedFile: 2)
            let cache = DebridLinkCache()
            let resolver = SpeculativeResolver(linkCache: cache)
            let key = DebridResolveKey.make(hash: fixtureHash, fileIdx: nil, season: 1, episode: 2)
            let refresh: @Sendable () async -> DebridLinkEntry? = {
                await resolver.prepareKnown(key: key, torrentID: "pack", fileID: 2, budgetKey: "show:1:2",
                    playbackKey: "show:1:2", refresh: true, provider: provider, sizeBytes: 1234)
            }
            let first = Task { await refresh() }
            try await waitUntil { await gate.arrivals == 1 }
            let second = Task { await refresh() }
            let indexedKey = DebridResolveKey.make(hash: fixtureHash, fileIdx: 2, season: 1, episode: 2)
            let indexed = Task {
                await resolver.prepareKnown(key: indexedKey, torrentID: "pack", fileID: 2, budgetKey: "show:1:2",
                    playbackKey: "show:1:2", refresh: true, provider: provider)
            }
            try await waitUntil { await resolver.claimCount(for: key) == 2 }
            first.cancel()
            await resolver.cancelPending()
            await gate.release()
            let a = await first.value, b = await second.value
            XCTAssertEqual(a?.url, b?.url)
            let alias = await indexed.value
            let indexedHit = await cache.entry(for: indexedKey)
            XCTAssertEqual(alias?.url, a?.url)
            XCTAssertEqual(indexedHit?.fileID, 2)
            let stored = await cache.entry(for: key)
            XCTAssertEqual(stored?.url, "https://media.invalid/pack/2")
            XCTAssertEqual(stored?.sizeBytes, 1234)
            let downloads = await provider.downloads
            XCTAssertEqual(downloads, [2])
            for file in 3...7 {
                let fresh = await resolver.prepareKnown(key: "key\(file)", torrentID: "pack", fileID: file,
                    budgetKey: "episode\(file)", playbackKey: nil, refresh: false, provider: provider)
                XCTAssertNotNil(fresh)
            }
            let seventh = await resolver.prepareKnown(key: "other", torrentID: "pack", fileID: 8,
                budgetKey: "other", playbackKey: nil, refresh: false, provider: provider)
            XCTAssertNil(seventh)
        }
    }

    func testPlayDoesNotWaitForAnOptionalRefreshWhileTheStoredLinkIsUsable() async throws {
        try await withFixture { _, _, _ in
            let gate = PlaybackStartupGate()
            defer { Task { await gate.release() } }
            let provider = PlaybackMintFixture(mint: gate, blockedFile: 2)
            let cache = DebridLinkCache()
            let resolver = SpeculativeResolver(linkCache: cache)
            let key = DebridResolveKey.make(hash: fixtureHash, fileIdx: nil, season: 1, episode: 2)
            let current = DebridLinkEntry(torrentID: "pack", fileID: 2, url: "https://media.invalid/current",
                mintedAt: Date().addingTimeInterval(-DebridLinkCache.linkLifetime + 600), playbackKey: "show:1:2")
            await cache.store(current, for: key)
            let refresh = Task {
                await resolver.prepareKnown(key: key, torrentID: "pack", fileID: 2, budgetKey: "show:1:2",
                    playbackKey: "show:1:2", refresh: true, provider: provider)
            }
            try await waitUntil { await gate.arrivals == 1 }
            let click = await bounded {
                await resolver.cachedOrPrepared(for: key, playbackKey: "show:1:2")?.url ?? ""
            }
            XCTAssertEqual(click, current.url)
            await gate.release()
            let fresh = await refresh.value
            XCTAssertEqual(fresh?.url, "https://media.invalid/pack/2")
        }
    }

    private func plan(addon: InstalledAddon) throws -> NextEpisodePlan {
        let videos = (1...3).map { (episode: Int) in
            Video(id: "episode-\(episode)", season: 1, episode: episode)
        }
        let item = MediaItem(id: "show", type: .series, name: "Show", videos: videos)
        return try XCTUnwrap(NextEpisodePlan.make(videos: videos, matchingID: "episode-1",
            season: 1, episode: 1, item: item, manifests: [addon.manifestURL]))
    }

    func testFirstEpisodeIsReadyAndPlayableWhileSecondLookaheadIsBlocked() async throws {
        try await withFixture { _, _, addon in
            let gate = PlaybackStartupGate(), log = PlaybackWarmLog()
            defer { Task { await gate.release() } }
            let cache = DebridLinkCache()
            let resolver = SpeculativeResolver(linkCache: cache)
            let provider = PlaybackMintFixture(mint: gate, blockedFile: 3)
            let current = ZeroWaitPlan.Current(hash: fixtureHash, fileIdx: 1, season: 1, episode: 1)
            let currentKey = DebridResolveKey.make(hash: fixtureHash, fileIdx: 1, season: 1, episode: 1)
            await cache.store(.init(torrentID: "pack", fileID: 1, url: "https://media.invalid/pack/1",
                                    mintedAt: Date(), playbackKey: "show:1:1"), for: currentKey)
            var hints = BehaviorHints()
            hints.fileIdx = 2
            hints.videoSize = 2_000_002
            let row = ScoredStream(stream: .init(infoHash: fixtureHash, behaviorHints: hints),
                                   addonName: "Fixture", addonLogo: nil)
            let targets = ZeroWaitPlan.targets(try plan(addon: addon), row: row)
            XCTAssertEqual(targets.map(\.fileIdx), [2, nil])
            let files = (1...3).map { DebridFile(id: $0, name: "Show.S01E0\($0).mkv", sizeBytes: 2_000_000 + Int64($0)) }
            let pass = Task {
                await ZeroWaitPlan.run(current: current, row: row, targets: targets, provider: provider,
                    account: nil, linkCache: cache, resolver: resolver, files: files,
                    onReady: { ready in await log.ready(ready) })
            }
            try await waitUntil { await gate.arrivals == 1 }
            let first = await log.firstReady
            XCTAssertEqual(first?.key, "\(fixtureHash)/2/2000002")
            let key = DebridResolveKey.make(hash: fixtureHash, fileIdx: 2, season: 1, episode: 2)
            let link = await resolver.cachedOrPrepared(for: key, playbackKey: "show:1:2")
            XCTAssertEqual(link?.url, first?.url)
            XCTAssertEqual(link?.fileID, 2)
            XCTAssertEqual(link?.sizeBytes, 2_000_002)
            await gate.release()
            let result = await pass.value
            XCTAssertEqual(result.0.minted, 2)
            let downloads = await provider.downloads
            XCTAssertEqual(downloads, [2, 3])
        }
    }

    func testEOFAdoptsPrewarmedSeasonFileWithoutDiscoveryOrASecondMint() async throws {
        try await withFixture { _, _, addon in
            Settings.shared.debrid = DebridSettings(enabled: true, torboxAPIKey: "pack-\(UUID())")
            let owner = PlaybackSourceAttempt.Scope.current
            let plan = try self.plan(addon: addon)
            let files = [DebridFile(id: 1, name: "Show.S01E01.mkv", sizeBytes: 800),
                         DebridFile(id: 2, name: "Show.S01E02.mkv", sizeBytes: 500)]
            let packHash = fixtureHash
            let cache = DebridLinkCache(), log = PlaybackWarmLog()
            let provider = PlaybackMintFixture()
            let resolver = SpeculativeResolver(linkCache: cache)
            let pack = SeasonPackAdvance(dependencies: .init(
                account: { owner.resolverAccount }, currentScope: { .current },
                torrent: { id in DebridTorrent(id: id, name: "Show", hash: packHash, status: .completed, files: files) },
                mint: { _, _ in throw DebridError.emptyResponse },
                preMint: { key, torrent, file, playbackKey, refresh in
                    await resolver.prepareKnown(key: key, torrentID: torrent, fileID: file, budgetKey: playbackKey,
                        playbackKey: playbackKey, refresh: refresh, provider: provider)
                },
                warm: { key, url, duration, size in
                    await log.send(.init(kind: .next, scope: owner, key: key, url: url,
                                         durationSeconds: duration, sizeBytes: size))
                },
                excludes: { _, _ in false }, linkCache: cache, now: { Date() }))
            let bridge = PlayerBridge(sessionHooks: PlaybackTestHooks(events: AsyncStream { $0.finish() }), seasonPack: pack)
            defer { bridge.stop() }
            let firstKey = DebridResolveKey.make(hash: fixtureHash, fileIdx: 1, season: 1, episode: 1, account: owner.resolverAccount)
            let firstLink = DebridLinkEntry(torrentID: "pack", fileID: 1, url: "https://media.invalid/pack/1",
                                            mintedAt: Date(), playbackKey: "show:1:1", sizeBytes: 800)
            let source = PlayerBridge.PlaybackSource(addonBase: addon.manifestURL, type: "series", id: plan.itemID,
                season: 1, episode: 1, matchToken: nil, matchName: nil, infoHash: fixtureHash, fileIdx: 1,
                sizeBytes: 800, nextEpisode: plan, durationSeconds: 2400)
            bridge.withPreparedLink(.init(resolveKey: firstKey, playbackKey: "show:1:1", scope: owner,
                                           generation: bridge.playGeneration, entry: firstLink)) {
                bridge.play(stream: .init(infoHash: fixtureHash, fileIdx: 1), title: "Show", source: source,
                            itemID: plan.itemID, mediaType: .series, season: 1, episode: 1, startFromBeginning: true)
            }
            let firstSession = try XCTUnwrap(bridge.activeSessionForTesting as? EmbeddedPlaybackSession)
            try await waitUntil { pack.ready(for: plan, scope: owner) != nil }
            pack.prewarm(for: plan, scope: owner, durationSeconds: 2400)
            try await waitUntil { await log.requests.count == 1 }
            let warm = await log.requests.first
            firstSession.handle("duration", 2400.0)
            firstSession.handle("playback-restart", nil)
            firstSession.handle("time-pos", 2399.0)
            firstSession.handle("end-file", "eof")
            try await waitUntil { bridge.nowPlaying?.episode == 2 && bridge.state == .buffering }
            let nextSession = try XCTUnwrap(bridge.activeSessionForTesting as? EmbeddedPlaybackSession)
            XCTAssertEqual(nextSession.identity.cacheKey, warm?.key)
            XCTAssertEqual(nextSession.identity.debridFileBytes, 500)
            XCTAssertEqual(nextSession.identity.resumeSeconds, 0)
            XCTAssertEqual(nextSession.identity.nextEpisode?.episode, 3)
            let downloads = await provider.downloads
            XCTAssertEqual(downloads, [2])
            XCTAssertTrue(StubURLProtocol.requests.isEmpty)
        }
    }

    func testSettledNextIsWarmedWithoutAnotherTickAndRevalidatedAtHandoff() async throws {
        try await withFixture { _, _, addon in
            let plan = try self.plan(addon: addon)
            let log = PlaybackWarmLog()
            let slot = PlaybackWarmSlot(send: { target, _ in await log.send(target) },
                                        discard: { key, _ in await log.discard(key) })
            let next = NextEpisodePrefetcher(zeroWait: ZeroWaitEpisodes(slot: slot))
            defer { next.reset() }
            var selection = StreamSelectionSettings()
            selection.autoplayMode = .firstStream
            selection.discoveryWait = -1
            Settings.shared.streamSelection = selection
            StubURLProtocol.install { _ in
                .init(body: Data(#"{"streams":[{"name":"Release","url":"https://media.invalid/e2"}]}"#.utf8))
            }
            let identity = PlaybackIdentity(itemID: plan.itemID, mediaType: .series, title: "Show", season: 1,
                episode: 1, resumeSeconds: 0, cacheKey: "\(fixtureHash)/1/2000001", nextEpisode: plan, durationSeconds: 2400)
            var sample = PlaybackTelemetry(sessionID: UUID(), itemID: plan.itemID, mediaType: "series", title: "Show",
                position: 2380, duration: 2400, paused: false, buffering: false)
            next.update(identity: identity, sample: sample)
            try await waitUntil { await log.requests.count == 1 }
            sample.paused = true
            next.update(identity: identity, sample: sample)
            let picked = await next.choose(plan, prior: nil)
            let row = try XCTUnwrap(picked)
            let warmed = await log.requests.first
            XCTAssertEqual(warmed?.url, row.stream.url)
            XCTAssertEqual(warmed?.kind, .next)
            let source = PlayerBridge.nextSource(row, plan: plan)
            XCTAssertEqual(warmed?.key, PlayerBridge.byteCacheKey(itemID: plan.itemID, season: plan.season,
                episode: plan.episode, source: source))
            XCTAssertNotEqual(warmed?.key, PlayerBridge.byteCacheKey(itemID: plan.itemID, season: 1, episode: 3, source: source))
            selection.excludedAddonIDs = [addon.id]
            Settings.shared.streamSelection = selection
            let removed = await next.choose(plan, prior: nil)
            XCTAssertNil(removed)
            let paths = StubURLProtocol.requests.compactMap(\.url).map(\.path).filter { $0.hasPrefix("/stream/") }
            XCTAssertEqual(paths, ["/stream/series/episode-2.json"])
        }
    }

    func testQuickStartSkipsUnsafeOrDuplicateLinksAndKeepsFirstEqualWinner() {
        func stream(_ url: String, _ size: Int64) -> Fastio.Stream {
            var hints = BehaviorHints()
            hints.cached = true
            hints.filename = "Movie.1080p.mkv"
            hints.videoSize = size
            return .init(url: url, behaviorHints: hints)
        }
        let pick = stream("https://media.invalid/pick", QuickStart.largePickBytes)
        let valid = stream("https://media.invalid/first", QuickStart.maxStartBytes)
        var protected = stream("https://media.invalid/private", QuickStart.maxStartBytes)
        protected.behaviorHints?.proxyHeaders = .init(request: ["X-Example": "required"])
        let rows = [stream("file:///local.mov", QuickStart.maxStartBytes), protected,
                    stream(" https://media.invalid/pick ", QuickStart.maxStartBytes),
                    stream("relative", QuickStart.maxStartBytes), valid, stream("https://media.invalid/tie", QuickStart.maxStartBytes)]
        XCTAssertEqual(QuickStart.startSource(for: pick, among: rows), valid)
        XCTAssertNil(QuickStart.startSource(for: pick, among: rows, automatic: false))
    }

    func testQuickStartWithoutAddonMetadataKeepsTheStarterAndOriginalResumePosition() async throws {
        try await withFixture { _, _, _ in
            let bridge = player()
            defer { bridge.stop() }
            var hints = BehaviorHints()
            hints.cached = true
            hints.videoSize = 60_000_000_000
            let pick = Fastio.Stream(url: "https://media.invalid/big", name: "Movie 2160p", behaviorHints: hints)
            hints.videoSize = 4_000_000_000
            let starter = Fastio.Stream(url: "https://media.invalid/fast", name: "Movie 1080p", behaviorHints: hints)
            let quick = try XCTUnwrap(QuickStart.startSource(for: pick, among: [pick, starter]))
            bridge.play(stream: pick, title: "Movie", itemID: "film", mediaType: .movie,
                        replacementPosition: 273.25, quickStart: (quick, nil))
            let opened = try XCTUnwrap(bridge.nowPlaying)
            XCTAssertEqual(opened.sizeBytes, starter.exactSizeBytes)
            XCTAssertEqual(opened.resumeSeconds, 273.25)
            XCTAssertEqual(opened.cacheKey, PlayerBridge.byteCacheKey(itemID: "film", season: nil, episode: nil,
                                                                      source: nil, linkStream: starter))
            XCTAssertNotEqual(opened.cacheKey, PlayerBridge.byteCacheKey(itemID: "film", season: nil, episode: nil,
                                                                         source: nil, linkStream: pick))
        }
    }

    func testConfigurationTracksOriginalLanguageSettingsAndTitleAcrossRapidPlays() async throws {
        try await withFixture { _, _, _ in
            var playback = Settings.shared.playback
            playback.preferredAudioLanguage = "original"
            playback.secondaryPreferredAudioLanguage = ""
            Settings.shared.playback = playback
            let engine = PlayerEngine()
            engine.prepareConfiguration()
            let english = engine.playbackConfiguration(title: "First title", originalLanguage: "en")
            let french = engine.playbackConfiguration(title: "Second title", originalLanguage: "fr")
            XCTAssertEqual(english.properties["alang"], "en,eng")
            XCTAssertEqual(french.properties["alang"], "fr,fra")
            XCTAssertEqual(french.properties["force-media-title"], "Second\u{00a0}title")
            playback.preferredSubtitleLanguage = "none"
            playback.secondaryPreferredSubtitleLanguage = ""
            Settings.shared.playback = playback
            let next = engine.playbackConfiguration(title: "Third", originalLanguage: "fr")
            XCTAssertEqual(next.properties["sid"], "no")
            XCTAssertEqual(next.properties["force-media-title"], "Third")
        }
    }

    func testBatchedMpvSetupPreservesWireOrderAndClearsPriorHeaders() async throws {
        let title = "Series · \"Episode\"\nTwo"
        let packet = await MpvIPC.prepareSetup(properties: ["aid": "auto"],
            headers: ["X-Test-B": "two", "X-Test-A": "one"], title: title, hasNext: true)
        func decode(_ packet: MpvIPC.Setup) throws -> [[Any]] {
            try packet.payload.split(separator: 10).map { line in
                let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
                return try XCTUnwrap(object["command"] as? [Any])
            }
        }
        let rows = try decode(packet)
        XCTAssertEqual(rows.count, 7)
        XCTAssertEqual(rows.first as? [String], ["set_property", "aid", "auto"])
        XCTAssertEqual(rows[1].last as? String, "user-data/fastio-sub-style")
        XCTAssertEqual(rows[2].last as? String, "user-data/fastio-next-still")
        XCTAssertEqual(rows[3].last as? [String], ["X-Test-A: one", "X-Test-B: two"])
        XCTAssertEqual(rows.last as? [String], ["script-message", "fastio-meta", title])
        let next = await MpvIPC.prepareSetup(properties: [:], headers: [:], title: "Movie", hasNext: false)
        let movie = try decode(next)
        XCTAssertEqual(movie.count, 5)
        XCTAssertEqual(movie[1].last as? [String], [])
    }

    /// The stub is the other end of an in-process Unix socket pair. It sends
    /// the two differently shaped replies together to exercise FIFO delivery.
    nonisolated private static func respond(_ fd: Int32) -> [String] {
        defer { Darwin.close(fd) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var bytes = [UInt8](repeating: 0, count: 4096)
        var buffer = Data()
        var operations: [String] = []
        var heldReply = ""
        var proxies = 0
        var refused = false
        while true {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard Darwin.poll(&descriptor, 1, 4_000) > 0 else { return operations + ["timeout"] }
            let count = Darwin.read(fd, &bytes, bytes.count)
            guard count > 0 else { return operations }
            buffer.append(contentsOf: bytes.prefix(count))
            while let newline = buffer.firstIndex(of: 10) {
                let line = Data(buffer[..<newline])
                buffer.removeSubrange(...newline)
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let op = object["op"] as? String else { return operations + ["malformed"] }
                operations.append(op)
                let reply: String
                switch op {
                case "stats": reply = #"{"ok":true,"hot_bytes":4}"#
                case "embedded": reply = #"{"ok":true,"mpv_socket":"fixture-socket"}"#
                case "warm":
                    if object["next"] as? Bool != true || object["upgrade"] != nil {
                        return operations + ["unbudgeted"]
                    }
                    if !refused, (object["key"] as? String)?.hasSuffix("/2/500") == true {
                        refused = true
                        reply = #"{"ok":true,"warmed":false}"#
                    } else { reply = #"{"ok":true,"warmed":true}"# }
                case "proxy":
                    proxies += 1
                    reply = proxies == 1 ? #"{"ok":true,"url":null}"#
                        : #"{"ok":true,"url":"http://127.0.0.1:1234/video"}"#
                default: reply = #"{"ok":true}"#
                }
                if operations.count == 2 { heldReply = reply + "\n"; continue }
                let response = Data((heldReply + reply + "\n").utf8)
                heldReply = ""
                let written = response.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
                if written != response.count { return operations + ["write-error"] }
            }
        }
    }

    func testDaemonSharesCapabilityProbeOrdersRepliesAndTransfersWarmOwnershipToOpen() async throws {
        try await withFixture { _, _, _ in
            var pair: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw Failure.socket }
            let peer = pair[1]
            let server = Task.detached { PlaybackQuickStartSpeedTests.respond(peer) }
            let daemon = await NvpDaemonClient.connectedForTests(pair[0])
            let available = await withTaskGroup(of: Bool.self) { group in
                for _ in 0..<20 { group.addTask { await daemon.isAvailable() } }
                var count = 0
                for await result in group { if result { count += 1 } }
                return count
            }
            XCTAssertEqual(available, 20)
            async let snapshot = daemon.cacheSnapshot()
            async let socket = daemon.standalonePlayerSocket()
            let (cached, path) = await (snapshot, socket)
            XCTAssertTrue(cached?.contains("hot_bytes") == true)
            XCTAssertEqual(path, "fixture-socket")

            let key = "\(fixtureHash)/1/500"
            let target = PlaybackWarmTarget(kind: .next, scope: .current, key: key,
                url: "https://media.invalid/2", durationSeconds: 2400, sizeBytes: 500)
            let first = UUID(), replacement = UUID()
            let admitted = await daemon.prepareWarm(target, owner: first)
            let reused = await daemon.prepareWarm(target, owner: replacement)
            XCTAssertTrue(admitted && reused)
            await daemon.discardWarm(key: key, owner: first)
            let opened = await daemon.open(key: key, url: target.url, start: 0, windowID: nil, owner: UUID())
            XCTAssertTrue(opened)
            await daemon.discardWarm(key: key, owner: replacement)
            let proxy = await daemon.proxyURL()
            XCTAssertEqual(proxy?.port, 1234)
            let busy = PlaybackWarmTarget(kind: .next, scope: .current, key: "\(fixtureHash)/2/500",
                url: "https://media.invalid/3", sizeBytes: 500)
            let refused = await daemon.prepareWarm(busy, owner: UUID())
            XCTAssertFalse(refused, "No unbudgeted fallback when nvp refuses a warm")
            let retried = await daemon.prepareWarm(busy, owner: UUID())
            XCTAssertTrue(retried, "An admission failure must not be cached as success")
            await daemon.shutdown()
            let operations = await server.value
            XCTAssertEqual(operations.filter { $0 == "stats" }.count, 2, "one probe and one explicit snapshot")
            XCTAssertEqual(operations.filter { $0 == "warm" }.count, 3)
            XCTAssertEqual(operations.filter { $0 == "proxy" }.count, 2)
            XCTAssertFalse(operations.contains("forget"))
            XCTAssertEqual(operations.count, 9)
        }
    }
}
