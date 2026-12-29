import Foundation
import CoreGraphics
import Dispatch
import XCTest
@testable import Fastio

/// A blocked child ignores cancellation so a stale return can be exercised
/// deterministically. Timeouts below are deadlock guards, never speed targets.
private actor DiscoveryGate {
    private var released = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var arrivals = 0

    func arrive() async {
        arrivals += 1
        if !released { await withCheckedContinuation { waiting.append($0) } }
    }

    func release() {
        released = true
        for waiter in waiting { waiter.resume() }
        waiting.removeAll()
    }
}

private actor HintOnlyProvider: DebridProvider {
    nonisolated let id = "offline"
    nonisolated let displayName = "Offline"
    private let gate: DiscoveryGate?
    private(set) var checks = 0
    private(set) var adds = 0
    private(set) var downloads: [Int] = []

    init(gate: DiscoveryGate? = nil) { self.gate = gate }

    func validateCredentials() async throws -> DebridAccount { DebridAccount() }
    func listTorrents() async throws -> [DebridTorrent] { [] }
    func checkCached(hashes: [String]) async throws -> [String: Bool] {
        checks += 1
        guard let gate else { throw DebridError.rateLimited(retryAfter: 120) }
        await gate.arrive()
        return Dictionary(uniqueKeysWithValues: hashes.map { ($0, true) })
    }

    func addMagnet(_ magnet: String, name: String?) async throws -> DebridTorrent {
        adds += 1
        // The addon index names E01. E02 has two equal-sized versions, so
        // only carrying the filename all the way to the picker can select B.
        return DebridTorrent(id: "pack", name: "Fixture", status: .completed, files: [
            DebridFile(id: 7, name: "A.S01E01.mkv", sizeBytes: 900),
            DebridFile(id: 8, name: "A.S01E02.mkv", sizeBytes: 900),
            DebridFile(id: 9, name: "B.S01E02.mkv", sizeBytes: 900)
        ])
    }

    func requestDownloadURL(torrentID: String, fileID: Int?) async throws -> URL {
        guard let fileID, let url = URL(string: "https://media.invalid/\(fileID)") else {
            throw DebridError.emptyResponse
        }
        downloads.append(fileID)
        return url
    }
}

@MainActor
final class ResolvedPlaybackAndDiscoverySpeedTests: XCTestCase {
    private typealias Scope = PlaybackSourceAttempt.Scope
    private let scope = Scope(profile: UUID(), account: "viewer", resolverAccount: "provider-digest")
    private let fixtureHash = String(repeating: "ab", count: 20)
    private let playbackKey = "tt1234567:1:2"
    private enum Failure: Error { case deadline }
    @MainActor private final class Observations {
        var generation = 1
        var published: [String] = []
        var attempts = 0
        var now = Date(timeIntervalSince1970: 1_000_000)
    }

    private func waitUntil(_ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw Failure.deadline }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func folder() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fastio-file-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func hintOnlyStream() -> Fastio.Stream {
        var hints = BehaviorHints()
        hints.fileIdx = 7
        hints.filename = "Show/B.S01E02.mkv"
        hints.videoSize = 900
        return Fastio.Stream(infoHash: " \(fixtureHash.uppercased())\n", behaviorHints: hints)
    }

    func testWeakHistoryAndSizeOnlyIdentitiesCannotWarm() throws {
        for invalid in [playbackKey, "\(playbackKey)/7/900", "-/-/-", "\(fixtureHash)/-/-", "\(fixtureHash)/-1/900",
                        "\(fixtureHash)/1/0", "\(fixtureHash)/2", "\(fixtureHash)/1/900/extra", "\(fixtureHash)/1/2.5",
                        "\(String(repeating: "z", count: 40))/7/900"] {
            XCTAssertFalse(ResolvedPlaybackFile.isValidKey(invalid), invalid)
        }
        XCTAssertNil(Fastio.Stream(infoHash: playbackKey).debridSelection(season: 1, episode: 2))
        XCTAssertNil(Fastio.Stream(infoHash: fixtureHash).debridSelection(season: 1, episode: nil))
        XCTAssertNil(ResolvedPlaybackFile.direct(scope: scope, playbackKey: playbackKey, hash: fixtureHash,
                                                  fileIdx: nil, sizeBytes: 900, linkDigest: nil))
        XCTAssertNil(ResolvedPlaybackFile.direct(scope: scope, playbackKey: playbackKey, hash: nil,
                                                 fileIdx: nil, sizeBytes: nil, linkDigest: playbackKey))
        let selection = try XCTUnwrap(ResolvedPlaybackFile.Selection(hash: fixtureHash, fileIdx: nil, season: 1,
                                                                      episode: 2, sizeBytes: 900))
        func file(_ id: Int?, _ row: String?) -> ResolvedPlaybackFile? {
            ResolvedPlaybackFile.provider(selection, scope: scope, playbackKey: playbackKey, torrentID: "pack",
                                          fileID: id, providerSize: 900, entryPlaybackKey: row)
        }
        XCTAssertNil(file(nil, playbackKey))
        XCTAssertNil(file(-1, playbackKey))
        XCTAssertNil(file(8, nil))
        XCTAssertNil(file(8, "tt1234567:1:3"))
        XCTAssertNil(ResolvedPlaybackFile.provider(selection, scope: scope, playbackKey: "tt1234567:1:3",
            torrentID: "pack", fileID: 8, providerSize: 900, entryPlaybackKey: "tt1234567:1:3"))
        let entry = DebridLinkEntry(torrentID: "pack", fileID: nil, url: "https://media.invalid/file",
                                    mintedAt: Date(), playbackKey: playbackKey, sizeBytes: 900)
        XCTAssertNil(PlaybackWarmTarget.resolved(kind: .details, scope: scope, entry: entry, hash: fixtureHash,
            fileIdx: nil, season: 1, episode: 2, sizeBytes: 900, playbackKey: playbackKey))
    }

    func testEqualSizedSiblingsProviderAndScopeChangesNeverShareKeys() throws {
        let keys = ResolvedPlaybackFile.KeySpace()
        func key(_ owner: Scope, episode: Int = 2, torrent: String = "pack", file: Int = 9,
                 size: Int64? = 900, index: Int? = nil) throws -> String {
            let row = "tt1234567:1:\(episode)"
            let selection = try XCTUnwrap(ResolvedPlaybackFile.Selection(hash: fixtureHash.uppercased(), fileIdx: index,
                season: 1, episode: episode))
            let resolved = try XCTUnwrap(ResolvedPlaybackFile.provider(selection, scope: owner, playbackKey: row,
                torrentID: torrent, fileID: file, providerSize: size, entryPlaybackKey: row, keys: keys))
            XCTAssertTrue(ResolvedPlaybackFile.isValidKey(resolved.cacheKey))
            XCTAssertEqual(resolved.cacheKey.split(separator: "/").count, 3)
            XCTAssertFalse(resolved.cacheKey.contains(owner.resolverAccount))
            XCTAssertFalse(resolved.cacheKey.contains(row))
            return resolved.cacheKey
        }
        let original = try key(scope)
        let alternatives = [
            try key(scope, episode: 3), try key(scope, file: 8), try key(scope, torrent: "other"),
            try key(scope, size: 901), try key(scope, index: 4),
            try key(Scope(profile: UUID(), account: scope.account, resolverAccount: scope.resolverAccount)),
            try key(Scope(profile: scope.profile, account: "other", resolverAccount: scope.resolverAccount)),
            try key(Scope(profile: scope.profile, account: scope.account, resolverAccount: "another-provider"))
        ]
        XCTAssertEqual(Set([original] + alternatives).count, alternatives.count + 1)
        XCTAssertEqual(try key(scope), original, "Conflicting lookups must not move an existing warm")
        XCTAssertTrue(try key(scope, size: nil).hasSuffix("/9/-"))
        XCTAssertNotEqual(try key(scope, size: nil), try key(scope, file: 8, size: nil))
        let siblings = [DebridFile(id: 8, name: "S01E01.mkv", sizeBytes: 900),
                        DebridFile(id: 9, name: "S01E02.mkv", sizeBytes: 900)]
        let pack = DebridEpisodePack(hash: fixtureHash, torrentID: "pack", account: "account", files: siblings, playingFileID: 8)
        XCTAssertNotEqual(pack.byteCacheKey(for: siblings[0]), pack.byteCacheKey(for: siblings[1]))
        let first = pack.stream(for: siblings[0])
        let remembered = RememberedStreamSource(itemID: "show", mediaType: "series", season: 1, episode: 1,
            addonID: nil, addonManifest: "fixture", addonName: "Fixture", stream: first, rememberedAt: Date(), linkAt: nil)
        XCTAssertTrue(remembered.matches(first))
        XCTAssertFalse(remembered.matches(pack.stream(for: siblings[1])))
        var noProof = remembered
        noProof.stream.behaviorHints?.filename = nil
        XCTAssertFalse(noProof.matches(noProof.stream))
    }

    func testDirectURLFallbackUsesExactBytesAndNeverLeaksTheLink() throws {
        let stream = Fastio.Stream(url: "https://media.invalid/film?token=private", name: "Film 3.2 GB")
        func file(_ stream: Fastio.Stream, row: String) throws -> ResolvedPlaybackFile {
            try XCTUnwrap(ResolvedPlaybackFile.direct(scope: scope, playbackKey: row, hash: stream.infoHash,
                fileIdx: stream.debridFileIdx, sizeBytes: stream.exactSizeBytes,
                linkDigest: ResolvedPlaybackFile.linkDigest(stream)))
        }
        let first = try file(stream, row: playbackKey)
        XCTAssertNil(first.sizeBytes)
        XCTAssertTrue(ResolvedPlaybackFile.isValidKey(first.cacheKey))
        XCTAssertTrue(first.cacheKey.hasSuffix("/-/-"))
        XCTAssertFalse(first.cacheKey.contains("private"))
        XCTAssertNotEqual(first, try file(stream, row: "tt1234567:1:3"))
        XCTAssertNotEqual(first, try file(Fastio.Stream(url: "https://media.invalid/sibling"), row: playbackKey))
        XCTAssertNil(ResolvedPlaybackFile.linkDigest(Fastio.Stream(url: "file:///local.mkv")))
        var protected = stream
        var hints = BehaviorHints()
        hints.proxyHeaders = .init(request: ["X-Fixture": "required"])
        protected.behaviorHints = hints
        XCTAssertNil(ResolvedPlaybackFile.linkDigest(protected))
    }

    func testContinueWatchingWarmMatchesTheRealPreparedPlayAndItsFractionalOffset() async throws {
        let directory = try folder()
        let previousDirectory = StoreLocation.overrideDirectory
        let previousHTTP = HTTP.sessionOverride
        StoreLocation.overrideDirectory = directory
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        HTTP.sessionOverride = session
        StubURLProtocol.install { _ in .init(status: 500) }
        let settings = Settings.shared
        let profiles = settings.profiles, data = settings.perProfile, previous = settings.activeProfileID
        let sessionID = settings.sessionProfileID, playback = settings.playback, debrid = settings.debrid
        let lifetime = DebridLinkCache.linkLifetime
        defer {
            settings.profiles = profiles
            settings.perProfile = data
            if let previous { settings.activateProfile(id: previous) }
            else { settings.activeProfileID = nil }
            if sessionID == nil { settings.clearProfileSession() }
            settings.playback = playback
            settings.debrid = debrid
            settings.flushPersistence()
            DebridLinkCache.linkLifetime = lifetime
            StubURLProtocol.uninstall()
            HTTP.sessionOverride = previousHTTP
            session.invalidateAndCancel()
            StoreLocation.overrideDirectory = previousDirectory
            try? FileManager.default.removeItem(at: directory)
        }

        let profile = Profile(name: "Offline")
        let addon = InstalledAddon(name: "Fixture", manifestURL: "https://fixture.invalid/manifest.json")
        settings.profiles = [profile]
        settings.perProfile = [profile.id.uuidString: ProfileData(addons: [addon])]
        settings.activateProfile(id: profile.id)
        var preferences = PlaybackSettings()
        preferences.externalPlayerEnabled = false
        preferences.embeddedPlayerEnabled = true
        preferences.alwaysResume = false
        settings.playback = preferences
        settings.debrid = DebridSettings(enabled: true, torboxAPIKey: "fixture-\(UUID())")
        DebridLinkCache.linkLifetime = 8100

        let owner = Scope.current
        let item = MediaItem(id: "tt1234567", type: .series, name: "Fixture")
        let video = Video(id: "opaque-second", season: 1, episode: 2)
        let entry = WatchHistoryEntry(id: playbackKey, itemID: item.id, mediaType: "series", title: item.name,
            positionSeconds: 417.625, durationSeconds: 2000, season: 1, episode: 2)
        let memory = StreamSourceMemory(directory: directory)
        let cache = DebridLinkCache(directory: directory)
        let row = ScoredStream(stream: hintOnlyStream(), addonName: addon.name, addonLogo: nil,
                               addonBase: addon.manifestURL, addonID: addon.id)
        await memory.remember(row, item: item, video: video, profileID: profile.id)
        let key = DebridResolveKey.make(hash: fixtureHash, fileIdx: 7, season: 1, episode: 2, account: owner.resolverAccount)
        let link = DebridLinkEntry(torrentID: "pack", fileID: 9, url: "https://media.invalid/9",
                                   mintedAt: Date(), playbackKey: entry.id, sizeBytes: 123_456_789)
        await cache.store(link, for: key)
        let resolved = await ResumePlaybackCoordinator.resumeWarm(for: entry, scope: owner, memory: memory, cache: cache)
        let warm = try XCTUnwrap(resolved)
        XCTAssertEqual(warm.key, "\(fixtureHash)/7/123456789")
        XCTAssertEqual(warm.sizeBytes, link.sizeBytes, "The provider's exact size supersedes the addon hint")
        XCTAssertEqual(warm.at, entry.positionSeconds)
        XCTAssertTrue(try XCTUnwrap(ContinueWatchingPrefetcher.Target.make(entry)).accepts(warm))
        let details = await ResumePlaybackCoordinator.cachedSource(for: item, memory: memory, cache: cache, history: [entry])
        let detailsWarm = try XCTUnwrap(details?.1.preparedWarm)
        XCTAssertTrue(detailsWarm.matches(warm))
        XCTAssertEqual(detailsWarm.at, entry.positionSeconds, "An explicit Resume ignores the automatic resume preference")
        XCTAssertEqual(PlayerBridge.byteCacheKey(itemID: item.id, season: 1, episode: 2,
                                                 source: details?.1, linkStream: details?.0), warm.key)
        let player = PlayerBridge(sessionHooks: PlaybackTestHooks(events: AsyncStream { $0.finish() }))
        defer { player.stop() }
        let coordinator = ResumePlaybackCoordinator(player: player, linkCache: cache, memory: memory)
        for restart in [false, true] {
            coordinator.play(entry, startOver: restart, item: item) { XCTFail("Unexpected source discovery") }
            try await waitUntil { coordinator.startingKey == nil }
            let opened = try XCTUnwrap((player.activeSessionForTesting as? EmbeddedPlaybackSession)?.identity)
            let opening = try XCTUnwrap(PlayerBridge.openingTarget(identity: opened,
                url: try XCTUnwrap(URL(string: link.url)), scope: owner))
            XCTAssertEqual(opened.cacheKey, warm.key)
            XCTAssertEqual(opened.debridLinkKey, key)
            XCTAssertEqual(opened.debridFileBytes, link.sizeBytes)
            XCTAssertEqual(opening.at, restart ? 0 : entry.positionSeconds)
            XCTAssertEqual(warm.matches(opening), !restart)
            XCTAssertEqual(detailsWarm.matches(opening), !restart)
            XCTAssertNil(PlayerBridge.openingTarget(identity: opened, url: try XCTUnwrap(URL(string: link.url)), scope: scope))
        }
        var sibling = entry
        sibling.episode = 3
        sibling.id = "tt1234567:1:3"
        let other = await ResumePlaybackCoordinator.resumeWarm(for: sibling, scope: owner, memory: memory, cache: cache)
        XCTAssertNil(other)

        var directRow = row
        directRow.stream = .init(url: "https://media.invalid/direct?token=short", name: "Film 3.2 GB")
        await memory.remember(directRow, item: item, video: video, profileID: profile.id)
        let direct = await ResumePlaybackCoordinator.resumeWarm(for: entry, scope: owner, memory: memory, cache: cache)
        let directWarm = try XCTUnwrap(direct)
        XCTAssertNotEqual(directWarm.key, warm.key)
        XCTAssertNil(directWarm.sizeBytes)
        coordinator.play(entry, startOver: false, item: item) { XCTFail("Direct link should stay local") }
        try await waitUntil { coordinator.startingKey == nil }
        let directOpen = try XCTUnwrap((player.activeSessionForTesting as? EmbeddedPlaybackSession)?.identity)
        let opening = try XCTUnwrap(PlayerBridge.openingTarget(identity: directOpen,
            url: try XCTUnwrap(URL(string: directWarm.url)), scope: owner))
        XCTAssertTrue(directWarm.matches(opening))

        var hints = BehaviorHints()
        hints.videoSize = 234_567_890
        let anonymous = Fastio.Stream(url: "https://media.invalid/x", behaviorHints: hints)
        let anonymousWarm = try XCTUnwrap(PlaybackWarmTarget.direct(kind: .details, scope: owner,
            stream: anonymous, playbackKey: entry.id, at: entry.positionSeconds, durationSeconds: nil))
        player.play(stream: anonymous, title: item.name, itemID: item.id, mediaType: .series,
                    season: 1, episode: 2, replacementPosition: entry.positionSeconds)
        let anonymousOpen = try XCTUnwrap(PlayerBridge.openingTarget(identity: try XCTUnwrap(player.nowPlaying),
            url: try XCTUnwrap(URL(string: anonymousWarm.url)), scope: owner))
        XCTAssertTrue(anonymousWarm.matches(anonymousOpen))
        XCTAssertEqual(anonymousOpen.sizeBytes, hints.videoSize)
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
        await cache.flush()
    }

    func testHintOnlyHoverAndClickShareTheSameFlightAndFilenamePicker() async throws {
        let directory = try folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = DebridLinkCache(directory: directory)
        let gate = DiscoveryGate(), provider = HintOnlyProvider(gate: gate)
        defer { Task { await gate.release() } }
        let resolver = SpeculativeResolver(linkCache: cache)
        let hover = try XCTUnwrap(hintOnlyStream().debridSelection(season: 1, episode: 2))
        var topLevel = hintOnlyStream()
        topLevel.fileIdx = -1
        XCTAssertEqual(topLevel.debridSelection(season: 1, episode: 2), hover)
        topLevel.fileIdx = 7
        topLevel.behaviorHints?.fileIdx = nil
        let click = try XCTUnwrap(topLevel.debridSelection(season: 1, episode: 2))
        XCTAssertEqual(hover, click)
        XCTAssertEqual(hover.filename, "Show/B.S01E02.mkv")
        XCTAssertEqual(hover.resolveKey(account: nil), "\(fixtureHash)|s1e2|7|f3")
        await resolver.prepare(selection: hover, title: "Show", playbackKey: playbackKey, provider: provider)
        try await waitUntil { await gate.arrivals == 1 }
        let key = click.resolveKey(account: nil)
        let row = playbackKey
        let joined = Task { await resolver.cachedOrPrepared(for: key, playbackKey: row) }
        try await waitUntil { await resolver.claimCount(for: key) == 1 }
        await resolver.cancelPending()
        await gate.release()
        let entry = await joined.value
        XCTAssertEqual(entry?.fileID, 9)
        XCTAssertEqual(entry?.sizeBytes, 900)
        let calls = await (provider.checks, provider.adds, provider.downloads)
        XCTAssertEqual(calls.0, 1)
        XCTAssertEqual(calls.1, 1)
        XCTAssertEqual(calls.2, [9])
        await cache.flush()
    }

    func testRejectedProviderCheckDoesNotRetryOnRepeatedHover() async throws {
        let directory = try folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let resolver = SpeculativeResolver(linkCache: DebridLinkCache(directory: directory))
        let provider = HintOnlyProvider()
        let selection = try XCTUnwrap(hintOnlyStream().debridSelection(season: 1, episode: 2))
        for _ in 0..<4 {
            await resolver.prepare(selection: selection, title: "Show", playbackKey: playbackKey, provider: provider)
            await resolver.finishPreparation(for: selection.resolveKey(account: nil))
        }
        let calls = await (provider.checks, provider.adds, provider.downloads)
        XCTAssertEqual(calls.0, 1)
        XCTAssertEqual(calls.1, 0)
        XCTAssertTrue(calls.2.isEmpty)
    }

    func testDecodedArtworkIsBoundedWhileBrowsingAndFullyReleasedForPlayback() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let mib = 1024 * 1024
        func box(cost: Int) -> CGImageBox {
            CGImageBox(image, animation: nil, encodedBytes: cost - image.bytesPerRow * image.height)
        }
        var pool = DecodedArtworkCache()
        for id in 0..<18 { pool.insert(box(cost: mib), for: "poster-\(id)") }
        pool.insert(box(cost: 16 * mib), for: "backdrop")
        pool.insert(box(cost: 17 * mib), for: "oversized")
        XCTAssertFalse(pool.contains("poster-0"))
        XCTAssertTrue(pool.contains("poster-17"))
        XCTAssertTrue(pool.contains("backdrop"))
        XCTAssertFalse(pool.contains("oversized"))
        XCTAssertEqual(pool.usage.bytes, 32 * mib)
        pool.removeAll()
        XCTAssertEqual(pool.usage.bytes, 0)
        XCTAssertEqual(pool.usage.count, 0)
    }

    func testMediaServerPublishesWhileEightHTTPAddonsRunAndPluginsStayCappedAtTwo() async throws {
        XCTAssertEqual(PluginStreamSources.maxConcurrentPlugins, 2)
        let addonGate = DiscoveryGate(), serverGate = DiscoveryGate()
        let addons = (0..<10).map { InstalledAddon(name: "Addon \($0)", manifestURL: "https://fixture.invalid/\($0)") }
        let server = ScoredStream(stream: .init(url: "https://server.invalid/file"), addonName: "Server",
                                  addonLogo: nil, sourceOrder: 4_000_000, providerKind: .server)
        let results = Observations()
        let task = Task { @MainActor in
            await StreamsLoader.discover(addons: addons, servers: {
                await serverGate.arrive()
                return ([server], ["Other server"])
            }, fetchAddon: { addon in
                await addonGate.arrive()
                return .init(addonID: addon.id, name: addon.name, logo: nil, addonBase: nil, streams: [], failed: false)
            }) { batch in
                switch batch {
                case .addon(let result): results.published.append(result.name)
                case .servers(let streams, let failures):
                    XCTAssertEqual(streams, [server])
                    XCTAssertEqual(failures, ["Other server"])
                    results.published.append("server")
                }
                return true
            }
        }
        defer {
            task.cancel()
            Task { await addonGate.release(); await serverGate.release() }
        }
        try await waitUntil { await addonGate.arrivals >= 8 }
        try await waitUntil { await serverGate.arrivals == 1 }
        XCTAssertTrue(results.published.isEmpty)
        await serverGate.release()
        try await waitUntil { results.published == ["server"] }
        let started = await addonGate.arrivals
        XCTAssertEqual(started, 8, "A server completion cannot free an addon slot")
        await addonGate.release()
        await task.value
        XCTAssertEqual(results.published.first, "server")
        XCTAssertEqual(Set(results.published.dropFirst()), Set(addons.map(\.name)))
        XCTAssertEqual(results.published.count, addons.count + 1)
    }

    func testSupersededDiscoveryRejectsLateChildrenAndStopsLaunchingAddons() async throws {
        let gate = DiscoveryGate()
        let addons = (0..<11).map { InstalledAddon(name: "Addon \($0)", manifestURL: "https://fixture.invalid/\($0)") }
        let results = Observations()
        let task = Task { @MainActor in
            await StreamsLoader.discover(addons: addons, servers: {
                await gate.arrive()
                return ([], [])
            }, fetchAddon: { addon in
                await gate.arrive()
                return .init(addonID: addon.id, name: addon.name, logo: nil, addonBase: nil, streams: [], failed: true)
            }) { _ in
                guard results.generation == 1 else { return false }
                results.published.append("stale")
                return true
            }
        }
        defer { task.cancel(); Task { await gate.release() } }
        try await waitUntil { await gate.arrivals >= 9 }
        results.generation = 2
        await gate.release()
        await task.value
        XCTAssertTrue(results.published.isEmpty)
        let started = await gate.arrivals
        XCTAssertEqual(started, 9, "Only the initial eight addons and the server may start")
    }

    func testOnlyAdmissionSuppressesTheSameLinkAndOffsetForTenMinutes() async throws {
        let results = Observations()
        let slot = PlaybackWarmSlot(send: { _, _ in
            results.attempts += 1
            return results.attempts > 1
        }, discard: { _, _ in })
        defer { slot.cancel() }
        let warmer = PlaybackWarmer(slot: slot, now: { results.now })
        let target = PlaybackWarmTarget(kind: .details, scope: scope, key: "\(fixtureHash)/7/900",
            url: "https://media.invalid/9", at: 73.5, sizeBytes: 900, playbackKey: playbackKey)
        warmer.submit(target)
        warmer.submit(target)
        XCTAssertEqual(warmer.metrics.skipped[.duplicate], 1)
        XCTAssertEqual(warmer.metrics.admitted, 0)
        try await waitUntil { warmer.metrics.rejected[.daemon] == 1 }
        XCTAssertEqual(results.attempts, 1, "A refusal never retries itself")
        warmer.submit(target)
        try await waitUntil { warmer.metrics.admitted == 1 }
        XCTAssertEqual(warmer.metrics.attempted, 2)
        warmer.submit(target)
        XCTAssertEqual(warmer.metrics.skipped[.recent], 1)
        var moved = target
        moved.at = 91
        warmer.submit(moved)
        try await waitUntil { warmer.metrics.admitted == 2 }
        var other = target
        other.at = 101
        warmer.submit(other)
        XCTAssertEqual(warmer.metrics.skipped[.budget], 1)
        XCTAssertEqual(results.attempts, 3)
        results.now.addTimeInterval(60)
        warmer.submit(other)
        try await waitUntil { warmer.metrics.admitted == 3 }
        results.now.addTimeInterval(599)
        warmer.submit(other)
        XCTAssertEqual(warmer.metrics.skipped[.recent], 2)
        results.now.addTimeInterval(1)
        warmer.submit(other)
        try await waitUntil { warmer.metrics.admitted == 4 }
        XCTAssertEqual(results.attempts, 5)
        warmer.stopBrowsing()
        warmer.submit(other)
        try await waitUntil { warmer.metrics.admitted == 5 }
        XCTAssertEqual(results.attempts, 6, "Discarded bytes are no longer available for adoption")
        other.sizeBytes = 901
        warmer.submit(other)
        XCTAssertEqual(warmer.metrics.rejected[.invalidTarget], 1)
    }

    func testLateAdmissionAfterCancellationCannotPoisonTheNextAttempt() async throws {
        let gate = DiscoveryGate()
        let slot = PlaybackWarmSlot(send: { _, _ in await gate.arrive(); return true }, discard: { _, _ in })
        defer { slot.cancel(); Task { await gate.release() } }
        let warmer = PlaybackWarmer(slot: slot)
        let target = PlaybackWarmTarget(kind: .details, scope: scope, key: "\(fixtureHash)/7/900",
            url: "https://media.invalid/9", at: 12, sizeBytes: 900, playbackKey: playbackKey)
        warmer.submit(target)
        try await waitUntil { await gate.arrivals == 1 }
        warmer.submit(nil)
        XCTAssertEqual(warmer.metrics.skipped[.cancelled], 1)
        warmer.submit(target)
        try await waitUntil { await gate.arrivals == 2 }
        await gate.release()
        try await waitUntil { warmer.metrics.admitted == 1 }
        XCTAssertEqual(warmer.metrics.attempted, 2)
        warmer.submit(.init(kind: .details, scope: scope, key: playbackKey, url: target.url))
        XCTAssertEqual(warmer.metrics.rejected[.invalidTarget], 1)
        XCTAssertEqual(warmer.metrics.attempted, 2)
    }

    func testSpeculativeReadsOfFullCachesNeverRewriteEitherFile() async throws {
        let directory = try folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = UUID(), date = Date()
        let profileDirectory = directory.appendingPathComponent("profiles/\(profile.uuidString)")
        try FileManager.default.createDirectory(at: profileDirectory, withIntermediateDirectories: true)
        let sources = profileDirectory.appendingPathComponent("stream-sources.json")
        let links = directory.appendingPathComponent("debrid-links.json")
        let rows = (0..<200).map { index in
            RememberedStreamSource(itemID: "film-\(index)", mediaType: "movie", season: nil, episode: nil,
                addonID: nil, addonManifest: "fixture", addonName: "Fixture",
                stream: .init(url: "https://media.invalid/\(index)"), rememberedAt: date,
                linkAt: date, lastUsedAt: date)
        }
        let entries = Dictionary(uniqueKeysWithValues: (0..<DebridLinkCache.maxEntries).map { (index: Int) in
            ("account/\(index)", DebridLinkEntry(torrentID: "pack", fileID: index,
                url: "https://media.invalid/\(index)", mintedAt: date, playbackKey: "film-\(index)"))
        })
        try JSONEncoder().encode(rows).write(to: sources)
        try JSONEncoder().encode(entries).write(to: links)
        let past = Date(timeIntervalSince1970: 1_000_000)
        for file in [sources, links] {
            try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: file.path)
        }
        let memory = StreamSourceMemory(directory: directory, waitForCommit: false)
        let cache = DebridLinkCache(directory: directory)
        for index in 0..<200 {
            let item = "film-\(index)"
            let source = await memory.selectedSource(itemID: item, mediaType: "movie", profileID: profile)
            let link = await cache.entry(for: "account/\(index)", playbackKey: item)
            XCTAssertEqual(source?.lastUsedAt, date)
            XCTAssertEqual(source?.stream.url, link?.url)
        }
        _ = await memory.source(itemID: "film-10", mediaType: "movie", profileID: profile)
        _ = await cache.entry(forPlaybackKey: "film-10", account: "account")
        await memory.flush()
        await cache.flush()
        for file in [sources, links] {
            let values = try file.resourceValues(forKeys: [.contentModificationDateKey])
            XCTAssertEqual(values.contentModificationDate, past, "Even a byte-identical rewrite would change mtime")
        }
    }

    func testWriteBehindPublishesBeforeDiskAndFlushKeepsOnlyTheNewestState() async throws {
        let directory = try folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let memory = StreamSourceMemory(directory: directory, waitForCommit: false)
        let cache = DebridLinkCache(directory: directory)
        let profile = UUID(), item = MediaItem(id: "film", type: .movie, name: "Film")
        let file = directory.appendingPathComponent("profiles/\(profile.uuidString)/stream-sources.json")
        let links = directory.appendingPathComponent("debrid-links.json")
        let release = DispatchSemaphore(value: 0)
        PersistenceWriter.shared.enqueue { @Sendable in _ = release.wait(timeout: .now() + 5) }
        defer { release.signal() }
        for index in 0..<10 {
            let link = "https://media.invalid/\(index)"
            let row = ScoredStream(stream: .init(url: link), addonName: "Fixture", addonLogo: nil, addonBase: "fixture")
            await memory.remember(row, item: item, video: nil, profileID: profile)
            await cache.store(.init(torrentID: "pack", fileID: index, url: link, mintedAt: Date(),
                                    playbackKey: item.id, sizeBytes: Int64(index + 1)), for: "account/file")
        }
        let selected = await memory.selectedSource(itemID: item.id, mediaType: "movie", profileID: profile)
        let cached = await cache.entry(for: "account/file")
        XCTAssertEqual(selected?.stream.url, "https://media.invalid/9")
        XCTAssertEqual(cached?.fileID, 9)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: links.path))
        release.signal()
        await memory.flush()
        await cache.flush()
        let persisted = try JSONDecoder().decode([RememberedStreamSource].self, from: Data(contentsOf: file))
        XCTAssertEqual(persisted.map(\.stream.url), ["https://media.invalid/9"])
        let reloaded = await DebridLinkCache(directory: directory).entry(for: "account/file")
        XCTAssertEqual(reloaded?.fileID, 9)
        XCTAssertEqual(reloaded?.sizeBytes, 10)
        await cache.invalidate(host: "media.invalid")
        await cache.flush()
        let invalidated = await DebridLinkCache(directory: directory).entry(for: "account/file")
        XCTAssertNil(invalidated)
        let late = ScoredStream(stream: .init(url: "https://media.invalid/late"),
                                addonName: "Fixture", addonLogo: nil, addonBase: "fixture")
        await memory.remember(late, item: item, video: nil, profileID: profile)
        await memory.profileRemoved(profile)
        await memory.remember(late, item: item, video: nil, profileID: profile)
        await memory.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
