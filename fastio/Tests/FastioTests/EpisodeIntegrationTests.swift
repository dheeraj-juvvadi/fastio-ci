import XCTest
@testable import Fastio

// Episode and renewal integration: the file index hint, episode-specific
// link keys and sizes on renewal and recovery, the proof an upgraded
// quick-start link needs before it is renewed, and per-profile cleanup.
// Deterministic fixtures only: temporary folders, no network, accounts,
// daemon, app state or user data.

/// Addons that advertise the torrent file index only in `behaviorHints`.
final class StreamFileIndexHintTests: XCTestCase {
    private let packHash = String(repeating: "c", count: 40)

    private func stream(_ json: String) throws -> Fastio.Stream {
        try JSONDecoder().decode(Fastio.Stream.self, from: Data(json.utf8))
    }

    func testHintedIndexIsUsedOnlyWhenTheTopLevelIndexIsMissingOrUnusable() throws {
        let hinted = try stream(#"{"infoHash":"\#(packHash)","behaviorHints":{"fileIdx":4,"filename":"Show.S01E02.mkv"}}"#)
        XCTAssertNil(hinted.fileIdx)
        XCTAssertEqual(hinted.behaviorHints?.fileIdx, 4)
        XCTAssertEqual(hinted.debridFileIdx, 4)

        let both = try stream(#"{"infoHash":"\#(packHash)","fileIdx":2,"behaviorHints":{"fileIdx":4}}"#)
        XCTAssertEqual(both.debridFileIdx, 2, "the top-level index wins")

        let negative = try stream(#"{"infoHash":"\#(packHash)","fileIdx":-1,"behaviorHints":{"fileIdx":3}}"#)
        XCTAssertEqual(negative.debridFileIdx, 3)

        XCTAssertNil(try stream(#"{"infoHash":"\#(packHash)","behaviorHints":{"fileIdx":-1}}"#).debridFileIdx)
        XCTAssertNil(try stream(#"{"infoHash":"\#(packHash)","behaviorHints":{"bingeGroup":"g"}}"#).debridFileIdx)
        XCTAssertNil(try stream(#"{"infoHash":"\#(packHash)"}"#).debridFileIdx)
    }

    func testHintedIndexNamesTheSameEpisodeKeyAsATopLevelIndex() throws {
        let hinted = try stream(#"{"infoHash":"\#(packHash)","behaviorHints":{"fileIdx":4}}"#)
        let indexed = Stream(infoHash: packHash, fileIdx: 4)
        XCTAssertEqual(DebridResolveKey.make(hash: packHash, fileIdx: hinted.debridFileIdx, season: 1, episode: 2, account: "a"),
                       DebridResolveKey.make(hash: packHash, fileIdx: indexed.debridFileIdx, season: 1, episode: 2, account: "a"))
        // Without any index an episode resolves by tag, under the by-episode key.
        let bare = try stream(#"{"infoHash":"\#(packHash)"}"#)
        XCTAssertEqual(DebridResolveKey.make(hash: packHash, fileIdx: bare.debridFileIdx, season: 1, episode: 2),
                       "\(packHash)|s1e2|auto|f3")
    }

    func testHintsKeepTheIndexThroughEncoding() throws {
        var hints = BehaviorHints()
        hints.fileIdx = 7
        hints.videoSize = 900
        let decoded = try JSONDecoder().decode(BehaviorHints.self, from: JSONEncoder().encode(hints))
        XCTAssertEqual(decoded, hints)
        XCTAssertNil(try JSONDecoder().decode(BehaviorHints.self, from: Data(#"{"videoSize":1}"#.utf8)).fileIdx)
    }
}

/// A renewed or recovered link keeps the provider size of its own file.
final class RenewedLinkSizeTests: XCTestCase {
    private var folder: URL!
    private let link = URL(string: "https://nexus-1.apac.tb-cdn.pw/dl/abc?token=new")!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("episode-sizes-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        StoreLocation.overrideDirectory = folder
    }

    override func tearDown() async throws {
        StoreLocation.overrideDirectory = nil
        try? FileManager.default.removeItem(at: folder)
    }

    func testRenewedLinkKeepsOnlyItsOwnFilesSize() async {
        let cache = DebridLinkCache()
        let key = "acct/\(UUID().uuidString)|s1e2|auto|f3"
        await cache.store(DebridLinkEntry(torrentID: "t", fileID: 8, url: "https://old.invalid/8",
                                          mintedAt: Date(), playbackKey: "show:1:2", sizeBytes: 500), for: key)
        await cache.storeRenewed(DebridLinkEntry(torrentID: "t", fileID: 8, url: "https://new.invalid/8",
                                                 mintedAt: Date(), playbackKey: "show:1:2"), for: key)
        var entry = await cache.entry(for: key)
        XCTAssertEqual(entry?.url, "https://new.invalid/8")
        XCTAssertEqual(entry?.sizeBytes, 500, "same torrent file: the provider size survives the renewal")

        await cache.storeRenewed(DebridLinkEntry(torrentID: "t", fileID: 8, url: "https://newer.invalid/8",
                                                 mintedAt: Date(), playbackKey: "show:1:2", sizeBytes: 501), for: key)
        entry = await cache.entry(for: key)
        XCTAssertEqual(entry?.sizeBytes, 501, "a known size is never replaced by the older one")

        await cache.storeRenewed(DebridLinkEntry(torrentID: "t", fileID: 99, url: "https://other.invalid/99",
                                                 mintedAt: Date(), playbackKey: "show:1:2"), for: key)
        entry = await cache.entry(for: key)
        XCTAssertEqual(entry?.fileID, 99)
        XCTAssertNil(entry?.sizeBytes, "another file never inherits a size")

        await cache.storeRenewed(DebridLinkEntry(torrentID: "t", fileID: -1, url: "https://bad.invalid",
                                                 mintedAt: Date()), for: key)
        entry = await cache.entry(for: key)
        XCTAssertEqual(entry?.fileID, 99, "a negative file ID is never stored")
    }

    func testRenewalTargetsCarryOnlyAPositiveSize() {
        let sized = LinkRenewalTarget.make(torrentID: "42", fileID: 7, torboxKey: "fixture-key", providerID: "torbox",
                                           cacheKey: "hash/-/500", url: link, profile: nil, playbackKey: "show:1:2",
                                           resolveKey: "acct/hash|s1e2|auto|f3", sizeBytes: 500)
        XCTAssertEqual(sized?.sizeBytes, 500)
        let zero = LinkRenewalTarget.make(torrentID: "42", fileID: 7, torboxKey: "fixture-key", providerID: "torbox",
                                          cacheKey: "hash/-/500", url: link, profile: nil, playbackKey: "show:1:2",
                                          sizeBytes: 0)
        XCTAssertNotNil(zero)
        XCTAssertNil(zero?.sizeBytes)
    }

    func testLiveRememberStoresTheRenewedLinkWithItsSizeUnderTheEpisodeKey() async {
        let key = "acct/\(UUID().uuidString.lowercased())|s1e2|auto|f3"
        let target = LinkRenewalTarget(cacheKey: "hash/-/500", torrentID: "42", fileID: 8, account: "acct",
                                       profile: nil, resolveKey: key, playbackKey: "show:1:2", sizeBytes: 500)
        let minted = Date()
        await LinkRenewalEnvironment.live(account: "acct").remember(target, link, minted)
        let entry = await DebridLinkCache.shared.entry(for: key, playbackKey: "show:1:2")
        XCTAssertEqual(entry?.url, link.absoluteString)
        XCTAssertEqual(entry?.torrentID, "42")
        XCTAssertEqual(entry?.fileID, 8)
        XCTAssertEqual(entry?.sizeBytes, 500)
        XCTAssertEqual(entry?.playbackKey, "show:1:2")
    }
}

/// Renewal and recovery store under the key playback resolved through, and
/// only for the account that minted the link.
@MainActor
final class SessionEpisodeKeyTests: XCTestCase {
    private var folder: URL!
    private let link = URL(string: "https://nexus-1.apac.tb-cdn.pw/dl/abc?token=old")!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("episode-keys-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        StoreLocation.overrideDirectory = folder
    }

    override func tearDown() async throws {
        StoreLocation.overrideDirectory = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private func episode(linkKey: String?, bytes: Int64? = 500) -> PlaybackIdentity {
        var identity = PlaybackIdentity(itemID: "show", mediaType: .series, title: "Show", season: 1, episode: 2,
                                        resumeSeconds: 0)
        identity.cacheKey = "hash/-/500"
        identity.debridLinkKey = linkKey
        identity.debridFileBytes = bytes
        return identity
    }

    func testDaemonSessionUsesTheResolvedEpisodeKeyOfItsOwnAccount() {
        let source = PlayerBridge.PlaybackSource(addonBase: nil, type: "series", id: "show", season: 1, episode: 2,
                                                 matchToken: nil, matchName: nil, infoHash: "HASH", fileIdx: 4)
        let resolved = "acctA/hash|s1e2|auto|f3"
        XCTAssertEqual(DaemonPlaybackSession.linkKey(identity: episode(linkKey: resolved), source: source, account: "acctA"),
                       resolved, "a pack episode keeps its by-episode key, not one rebuilt from the addon index")
        XCTAssertEqual(DaemonPlaybackSession.linkKey(identity: episode(linkKey: resolved), source: source, account: "acctB"),
                       DebridResolveKey.make(hash: "HASH", fileIdx: 4, season: 1, episode: 2, account: "acctB"),
                       "another account's key is never written to")
        XCTAssertEqual(DaemonPlaybackSession.linkKey(identity: episode(linkKey: nil), source: source, account: "acctA"),
                       "acctA/hash|s1e2|4|f3")
        XCTAssertNil(DaemonPlaybackSession.linkKey(identity: episode(linkKey: resolved), source: nil, account: ""))
        XCTAssertNil(DaemonPlaybackSession.linkKey(identity: episode(linkKey: nil), source: nil, account: "acctA"))
    }

    func testEmbeddedRenewalKeepsTheEpisodeKeyAndSizeOnlyForTheResolvedFileOfItsAccount() throws {
        let key = "fixture-key"
        let account = DebridResolveKey.account(key)
        var identity = episode(linkKey: "\(account)/hash|s1e2|auto|f3")
        identity.cloudCaptions = CloudCaptionSource(torrentID: "42", videoID: 8,
                                                    account: try XCTUnwrap(DownloadItem.identity(for: key)), knownFiles: nil)
        func target(_ identity: PlaybackIdentity, torrentID: String? = "42", fileID: Int? = 8) -> LinkRenewalTarget? {
            EmbeddedPlaybackSession.renewalTarget(identity: identity, cacheKey: identity.cacheKey, url: link,
                                                  torrentID: torrentID, fileID: fileID, torboxKey: key, profile: nil,
                                                  direct: false, quickStart: false)
        }
        let resolved = try XCTUnwrap(target(identity))
        XCTAssertEqual(resolved.resolveKey, identity.debridLinkKey)
        XCTAssertEqual(resolved.sizeBytes, 500)

        var foreign = identity
        foreign.debridLinkKey = "someone-else/hash|s1e2|auto|f3"
        let unkeyed = try XCTUnwrap(target(foreign))
        XCTAssertNil(unkeyed.resolveKey, "a key from another account is never renewed into")
        XCTAssertNil(unkeyed.sizeBytes)

        // A cloud file with no resolved torrent: no provider size to vouch for.
        XCTAssertNil(try XCTUnwrap(target(identity, torrentID: nil, fileID: nil)).sizeBytes)
    }
}

/// An upgraded quick-start pick renews only when the link cache proves its
/// exact TorBox file, episode and account.
final class UpgradedLinkRenewalProofTests: XCTestCase {
    private let pickURL = "https://store-7.apac.tb-cdn.pw/dl/pick?token=a"
    private let key = "fixture-key"

    private var account: String { DebridResolveKey.account(key) }
    private var owner: String { DownloadItem.identity(for: key)! }

    private func upgrade(resolveKey: String?? = .none, url: String? = nil) -> UpgradeTarget {
        UpgradeTarget(url: url ?? pickURL, cacheKey: "pick/3/20000000000", sizeBytes: 20_000_000_000, label: "4K",
                      resolveKey: resolveKey ?? "\(account)/hash|s1e2|3|f3")
    }

    private func entry(url: String? = nil, playbackKey: String? = "show:1:2", fileID: Int? = 3,
                       torrentID: String = "77") -> DebridLinkEntry {
        DebridLinkEntry(torrentID: torrentID, fileID: fileID, url: url ?? pickURL, mintedAt: Date(timeIntervalSince1970: 100),
                        playbackKey: playbackKey, sizeBytes: 20_000_000_000)
    }

    private func target(_ upgrade: UpgradeTarget, _ entry: DebridLinkEntry?, linkAccount: String? = nil,
                        owner: String?? = .none, current: String?? = .none,
                        provider: String = "torbox") -> LinkRenewalTarget? {
        EmbeddedPlaybackSession.upgradeRenewalTarget(upgrade: upgrade, entry: entry, linkAccount: linkAccount ?? account,
                                                     torboxIdentity: owner ?? self.owner,
                                                     currentIdentity: current ?? self.owner,
                                                     providerID: provider, profile: nil, playbackKey: "show:1:2")
    }

    func testAProvenPickRenewsItsOwnFileUnderItsEpisodeKey() throws {
        let renewal = try XCTUnwrap(target(upgrade(), entry()))
        XCTAssertEqual(renewal.cacheKey, "pick/3/20000000000", "nvp's key for the pick, which playback now reads")
        XCTAssertEqual(renewal.torrentID, "77")
        XCTAssertEqual(renewal.fileID, 3)
        XCTAssertEqual(renewal.account, owner)
        XCTAssertEqual(renewal.resolveKey, "\(account)/hash|s1e2|3|f3")
        XCTAssertEqual(renewal.playbackKey, "show:1:2")
        XCTAssertEqual(renewal.sizeBytes, 20_000_000_000)
    }

    func testAnythingUnprovenKeepsThePickUnrenewed() {
        XCTAssertNil(target(upgrade(), nil), "nothing in the cache")
        XCTAssertNil(target(upgrade(), entry(url: "https://store-7.apac.tb-cdn.pw/dl/pick?token=b")),
                     "the cache holds a different link")
        XCTAssertNil(target(upgrade(), entry(playbackKey: "show:1:3")), "minted for another episode")
        XCTAssertNil(target(upgrade(), entry(playbackKey: nil)), "an undated legacy entry proves no episode")
        XCTAssertNil(target(upgrade(), entry(fileID: nil)), "no file ID")
        XCTAssertNil(target(upgrade(), entry(fileID: -1)))
        XCTAssertNil(target(upgrade(), entry(torrentID: "")))
        XCTAssertNil(target(upgrade(resolveKey: .some(nil)), entry()), "the pick had no hash or no TorBox key")
        XCTAssertNil(target(upgrade(resolveKey: "other-account/hash|s1e2|3|f3"), entry()),
                     "a key minted by another account")
        XCTAssertNil(target(upgrade(), entry(), linkAccount: ""))
        XCTAssertNil(target(upgrade(), entry(), current: .some(nil)), "the key was removed since the start")
        XCTAssertNil(target(upgrade(), entry(), current: "replaced"), "the key was replaced since the start")
        XCTAssertNil(target(upgrade(), entry(), owner: .some(nil)))
        XCTAssertNil(target(upgrade(), entry(), provider: "realdebrid"))
        let redirect = "https://addon.example/resolve/torbox/abc"
        XCTAssertNil(target(upgrade(url: redirect), entry(url: redirect)), "an addon redirect is not a TorBox link")
    }

    func testPickKeyMatchesTheKeyItsLinkWasMintedUnder() {
        var hints = BehaviorHints()
        hints.fileIdx = 3
        let pick = Stream(url: pickURL, infoHash: "HASH", behaviorHints: hints)
        XCTAssertEqual(UpgradeTarget.resolveKey(for: pick, season: 1, episode: 2, torboxKey: " \(key) "),
                       DebridResolveKey.make(hash: "hash", fileIdx: 3, season: 1, episode: 2, account: account))
        XCTAssertEqual(UpgradeTarget.resolveKey(for: Stream(url: pickURL, infoHash: "HASH"), season: nil, episode: nil,
                                                torboxKey: key),
                       "\(account)/hash|auto|f2")
        XCTAssertNil(UpgradeTarget.resolveKey(for: pick, season: 1, episode: 2, torboxKey: "  "))
        XCTAssertNil(UpgradeTarget.resolveKey(for: Stream(url: pickURL), season: 1, episode: 2, torboxKey: key))
    }
}

/// A deleted profile's remembered sources (which can hold stream links) go
/// with it; other profiles and other files are untouched.
final class StreamSourceMemoryProfileRemovalTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("episode-memory-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func row(_ url: String) -> ScoredStream {
        ScoredStream(stream: Stream(url: url), addonName: "Fixture", addonLogo: nil,
                     addonBase: "https://addon.invalid", addonID: UUID())
    }

    private func file(_ profile: UUID) -> URL {
        folder.appendingPathComponent("profiles").appendingPathComponent(profile.uuidString)
            .appendingPathComponent("stream-sources.json")
    }

    func testRemovedProfileForgetsItsSourcesAndRefusesLateWrites() async {
        let memory = StreamSourceMemory(directory: folder)
        let gone = UUID(), kept = UUID()
        let item = MediaItem(id: "movie", type: .movie, name: "Movie")
        await memory.remember(row("https://media.invalid/a"), item: item, video: nil, profileID: gone)
        await memory.remember(row("https://media.invalid/b"), item: item, video: nil, profileID: kept)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file(gone).path))

        await memory.profileRemoved(gone)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file(gone).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file(gone).deletingLastPathComponent().path),
                       "the emptied profile folder goes too")
        let removed = await memory.source(itemID: "movie", mediaType: "movie", profileID: gone)
        XCTAssertNil(removed)
        let selected = await memory.selectedSource(itemID: "movie", mediaType: "movie", profileID: gone)
        XCTAssertNil(selected)

        // A playback confirmed after the deletion never recreates the file.
        await memory.remember(row("https://media.invalid/late"), item: item, video: nil, profileID: gone)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file(gone).path))

        let other = await memory.source(itemID: "movie", mediaType: "movie", profileID: kept)
        XCTAssertEqual(other?.stream.url, "https://media.invalid/b")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file(kept).path))

        // A fresh store (next launch) reads nothing back for the removed profile.
        let relaunched = StreamSourceMemory(directory: folder)
        let reread = await relaunched.source(itemID: "movie", mediaType: "movie", profileID: gone)
        XCTAssertNil(reread)
    }

    func testAnotherStoresFileKeepsTheProfileFolder() async throws {
        let memory = StreamSourceMemory(directory: folder)
        let profile = UUID()
        await memory.remember(row("https://media.invalid/a"), item: MediaItem(id: "m", type: .movie, name: "M"),
                              video: nil, profileID: profile)
        let neighbour = file(profile).deletingLastPathComponent().appendingPathComponent("other-store.json")
        try Data("{}".utf8).write(to: neighbour)
        await memory.profileRemoved(profile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file(profile).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: neighbour.path), "only its own file is removed")
    }
}
