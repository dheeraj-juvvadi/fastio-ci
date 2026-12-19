import XCTest
@testable import Fastio

/// All facts here are synthetic. These fixtures use no shared profile,
/// ResponseCache, API client, network session or DownloadManager instance.
enum EpisodeAutomationFixture {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let profile = UUID()
    static let addon = UUID()
    static let candidateHash = String(repeating: "b", count: 40)
    static let originalHash = String(repeating: "a", count: 40)
    static let showID = "tt0123456"
    static let name = "The.Harbour.S02E03.1080p.mkv"
    static let key = EpisodeAutomationKey(id: showID, type: "series", season: 2, episode: 3)!

    static func scope(profile: UUID = EpisodeAutomationFixture.profile, generation: Int = 7, account: String? = "synthetic",
                      selection: StreamSelectionSettings = .init()) -> EpisodeAutomationScope {
        EpisodeAutomationScope(profile: profile, generation: generation, account: account,
                               selection: selection, addons: [addon])
    }

    static func row(hash: String = candidateHash, filename: String = name, cached: Bool? = true,
                    addonID: UUID = addon, bytes: Int64? = 2000) -> ScoredStream {
        var hints = BehaviorHints()
        hints.cached = cached
        hints.filename = filename
        hints.videoSize = bytes
        return ScoredStream(stream: Fastio.Stream(infoHash: hash, fileIdx: 72, name: "The Harbour",
                                                   behaviorHints: hints),
                            addonName: "Fixture", addonLogo: nil, addonID: addonID)
    }

    static func evidence(_ value: String = "1", age: TimeInterval = 4) -> CachedEntry {
        .init(data: Data(value.utf8), fetchedAt: now.addingTimeInterval(-age))
    }

    static func source(_ row: ScoredStream = EpisodeAutomationFixture.row(), fact: CachedEntry? = evidence(),
                       selection: StreamSelectionSettings = .init()) -> EpisodeAutomationSource? {
        .init(key: key, row: row, fact: fact, now: now, selection: selection, enabledAddons: [addon])
    }

    static func download(quality: String? = "720p", state: DownloadState = .completed,
                         hash: String? = originalHash) -> DownloadItem {
        DownloadItem(title: "The Harbour", subtitle: quality.map { "Low tide · \($0)" },
                     itemID: showID, mediaType: "series", season: 2, episode: 3, fileName: "The Harbour S02E03.mkv",
                     infoHash: hash, fileIdx: 17, bytesReceived: 1000, bytesTotal: 1000, state: state)
    }

    static func cloud(name: String = EpisodeAutomationFixture.name, id: String = "23", fileID: String = "9",
                      bytes: Int64? = 2000) -> LibraryCloudItem {
        let file = LibraryCloudFile(providerID: fileID, name: name, size: bytes, mime: "video/x-matroska")
        return LibraryCloudItem(kind: .torrent, providerID: id, name: "The Harbour S02", status: "cached",
                                ready: true, files: [file], hash: candidateHash,
                                activity: CloudActivity(active: false, present: true, finished: true))
    }

    static func board(_ items: [LibraryCloudItem] = [], queued: [LibraryCloudItem] = [],
                      plan: Int? = 1, failures: [LibraryCloudKind] = []) -> CloudBoard {
        let extras = CloudExtras(account: .available(.init(plan: plan)), queued: queued)
        return CloudBoard(items: items, extras: extras, failures: failures, profile: CloudProfileIndex(.init()), now: now)
    }
}

final class EpisodeAutomationQueueTests: XCTestCase {
    private typealias F = EpisodeAutomationFixture
    private func copies(_ sources: [EpisodeAutomationSource], _ downloads: [DownloadItem] = [F.download()],
                        enabled: Bool = true, offset: TimeInterval = 0) -> [EpisodeAutomationCopy] {
        EpisodeAutomationQueue.copies(downloads: downloads, sources: sources, enabled: enabled, now: F.now.addingTimeInterval(offset))
    }

    func testNoBadgeAloneOrMissingNegativeStaleFutureCacheFact() {
        var badge = F.row(cached: nil)
        badge.stream.name = "[TB+] 1080p"
        XCTAssertNil(F.source(badge, fact: nil))
        XCTAssertNil(F.source(fact: F.evidence("0")))
        XCTAssertNil(F.source(fact: F.evidence("true")))
        XCTAssertNil(F.source(fact: F.evidence(age: CacheKind.checkCached.ttl)))
        XCTAssertNil(F.source(fact: F.evidence(age: -1)))
        XCTAssertNotNil(F.source(fact: F.evidence(age: CacheKind.checkCached.ttl - 1)))
        XCTAssertNil(F.source(F.row(cached: false)))
        var pending = F.row()
        pending.stream.name = "[TB⏳] 1080p"
        XCTAssertNil(F.source(pending))
    }

    func testInvalidHashesAndNonEpisodeIdentitiesFailClosed() {
        for value in ["", "1234", String(repeating: "0", count: 40), String(repeating: "z", count: 40)] {
            XCTAssertNil(F.source(F.row(hash: value)), value)
        }
        XCTAssertEqual(F.source(F.row(hash: F.candidateHash.uppercased()))?.hash, F.candidateHash)
        XCTAssertNil(EpisodeAutomationKey(id: F.showID, type: "movie", season: 2, episode: 3))
        XCTAssertNil(EpisodeAutomationKey(id: "", type: "series", season: 2, episode: 3))
        XCTAssertNil(EpisodeAutomationKey(id: F.showID, type: "series", season: 0, episode: 3))
        XCTAssertNil(EpisodeAutomationKey(id: F.showID, type: "series", season: 2, episode: 0))
        XCTAssertNil(EpisodeAutomationKey(id: F.showID, type: "series", season: 2, episode: nil))
    }

    func testWrongAmbiguousUnplayableAndMislabelledRowsAreRejected() {
        for name in ["Harbour.S01E03.1080p.mkv", "Harbour.S02E04.1080p.mkv", "Harbour.S02E03E04.1080p.mkv",
                     "Harbour.S02E03.1080p.sample.mkv", "Harbour.S02E03.1080p.srt", "Harbour.S02E03.mkv",
                     "Harbour.S02E03.720p.2160p.mkv", "Harbour.S02E03.4K.upscaled.mkv", "Harbour.2160p.mkv"] {
            XCTAssertNil(F.source(F.row(filename: name)), name)
        }
        XCTAssertNil(F.source(F.row(bytes: 0)))
        var missing = F.row()
        missing.stream.behaviorHints?.filename = nil
        XCTAssertNil(F.source(missing))
        var displayOnly = F.row(filename: "Harbour.S02E03.mkv")
        displayOnly.stream.name = "2160p"
        XCTAssertNil(F.source(displayOnly))
    }

    func testCurrentProfileSourceRestrictionsApplyToReview() {
        XCTAssertNil(F.source(F.row(addonID: UUID())))
        var selection = StreamSelectionSettings()
        selection.excludedAddonIDs = [F.addon]
        XCTAssertNil(F.source(selection: selection))
        selection = .init()
        selection.excludedResolutions = ["1080p"]
        XCTAssertNil(F.source(selection: selection))
        selection = .init()
        selection.requiredLanguage = "french"
        XCTAssertNil(F.source(selection: selection))
        selection = .init()
        selection.sourceScope = .plugins
        XCTAssertNil(F.source(selection: selection))
    }

    func testDisabledUnfinishedIncompleteAndNoBaselineNeverQueue() throws {
        let source = try XCTUnwrap(F.source())
        XCTAssertTrue(copies([source], enabled: false).isEmpty)
        XCTAssertTrue(copies([source], []).isEmpty)
        for state in [DownloadState.queued, .downloading, .paused, .failed] {
            XCTAssertTrue(copies([source], [F.download(state: state)]).isEmpty)
        }
        var short = F.download()
        short.bytesReceived = 999
        XCTAssertTrue(copies([source], [short]).isEmpty)
        XCTAssertTrue(copies([source], [F.download(quality: nil)]).isEmpty)
        XCTAssertTrue(copies([source], [F.download(quality: "480p 720p")]).isEmpty)
        XCTAssertTrue(copies([source], [F.download(), F.download(quality: nil)]).isEmpty)
    }

    func testStrictlyHigherResolutionOnlyEvenForBiggerFile() throws {
        let source = try XCTUnwrap(F.source())
        XCTAssertTrue(copies([source], [F.download(quality: "1080p")]).isEmpty)
        XCTAssertTrue(copies([source], [F.download(quality: "4K")]).isEmpty)
        XCTAssertTrue(copies([source], [F.download(), F.download(quality: "2160p")]).isEmpty)
        XCTAssertTrue(copies([source], [F.download(hash: F.candidateHash.uppercased())]).isEmpty)
        XCTAssertTrue(copies([source], offset: CacheKind.checkCached.ttl).isEmpty)
        XCTAssertEqual(copies([source]).first?.detail, "S02E03 · 720p → 1080p")
    }

    func testDistinctShowSeasonAndEpisodeRequired() throws {
        let source = try XCTUnwrap(F.source())
        var wrong = F.download()
        wrong.itemID = "another"
        XCTAssertTrue(copies([source], [wrong]).isEmpty)
        wrong = F.download()
        wrong.season = 3
        XCTAssertTrue(copies([source], [wrong]).isEmpty)
        wrong = F.download()
        wrong.episode = 4
        XCTAssertTrue(copies([source], [wrong]).isEmpty)
    }

    func testBestSingleCopyStableAcrossRepeatedOrReorderedSources() throws {
        let hd = try XCTUnwrap(F.source())
        let a = try XCTUnwrap(F.source(F.row(hash: String(repeating: "c", count: 40), filename: "Harbour.S02E03.2160p.mkv")))
        let b = try XCTUnwrap(F.source(F.row(hash: String(repeating: "d", count: 40), filename: "Harbour.S02E03.4K.mkv")))
        let item = F.download()
        let original = item
        let result = copies([hd, b, a, hd, a], [item])
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.source, a)
        XCTAssertEqual(result, copies([a, b, hd], [item]))
        XCTAssertEqual(result.first?.original, original.id)
        XCTAssertEqual(item, original)
    }

    func testQueuedOrAlreadyDownloadedCandidateWinsOverProposal() throws {
        let source = try XCTUnwrap(F.source())
        XCTAssertTrue(copies([source], [F.download(), F.download(state: .queued, hash: F.candidateHash)]).isEmpty)
        var cloudFile = F.download(hash: F.candidateHash)
        cloudFile.itemID = nil
        cloudFile.season = nil
        cloudFile.episode = nil
        XCTAssertTrue(copies([source], [F.download(), cloudFile]).isEmpty)
    }

    func testSavingOneMemberDoesNotSuppressAnotherEpisodeInTheSamePack() throws {
        let source = try XCTUnwrap(F.source())
        var legacy = F.download(hash: F.candidateHash)
        legacy.itemID = nil
        legacy.season = nil
        legacy.episode = nil
        legacy.fileName = "The.Harbour.S02E04.1080p.mkv"
        XCTAssertEqual(copies([source], [F.download(), legacy]).count, 1)
        legacy.fileName = "The.Harbour.S02E03.1080p.mkv"
        XCTAssertTrue(copies([source], [F.download(), legacy]).isEmpty)
        legacy.fileName = "Unknown.mkv"
        XCTAssertTrue(copies([source], [F.download(), legacy]).isEmpty)
    }

    func testConfirmedSeparateFileKeepsLocatorAndBecomesTheNextQualityBaseline() throws {
        let hd = try XCTUnwrap(F.source())
        let high = try XCTUnwrap(F.source(F.row(hash: String(repeating: "d", count: 40), filename: "Harbour.S02E03.2160p.mkv")))
        var original = F.download()
        original.sourceURL = "https://invalid.test/do-not-transfer"
        original.requestHeaders = ["X-Fixture": "private"]
        let before = original
        let queue = copies([hd, high], [original])
        let copy = try XCTUnwrap(queue.first)
        var file = DownloadItem(title: "provider", fileName: "Harbour.S02E03.2160p.mkv", infoHash: high.hash)
        let locator = LibraryCloudLocator(kind: .torrent, item: "21", file: "8")
        file.cloudFile = locator
        file.cloudAccount = "local-test"
        XCTAssertTrue(copy.applyMetadata(to: &file, downloads: [original]))
        XCTAssertEqual(original, before)
        XCTAssertNotEqual(original.id, file.id)
        XCTAssertNotEqual(original.fileName, file.fileName)
        XCTAssertEqual(EpisodeAutomationKey(file), F.key)
        XCTAssertEqual(file.cloudFile, locator)
        XCTAssertEqual(file.episodeUpgradeOf, original.id)
        XCTAssertEqual(file.subtitle, "S02E03 · 2160p")
        XCTAssertEqual(file.sourceURL, "")
        XCTAssertTrue(file.requestHeaders.isEmpty)
        XCTAssertTrue(copies([hd, high], [original, file]).isEmpty)
        file.state = .completed
        file.bytesReceived = 2000
        file.bytesTotal = 2000
        XCTAssertTrue(copies([hd], [original, file]).isEmpty)
    }

    func testHandoffRejectsStaleOriginalCollisionWrongHashOrInterveningDownload() throws {
        let source = try XCTUnwrap(F.source())
        let original = F.download()
        let proposal = try XCTUnwrap(copies([source], [original]).first)
        var file = DownloadItem(title: "provider", fileName: F.name, infoHash: source.hash)
        file.cloudFile = LibraryCloudLocator(kind: .torrent, item: "11", file: "8")
        file.cloudAccount = "local-test"
        XCTAssertFalse(proposal.applyMetadata(to: &file, downloads: []))
        XCTAssertFalse(proposal.applyMetadata(to: &file, downloads: [original, F.download(state: .queued)]))
        file.infoHash = F.originalHash
        XCTAssertFalse(proposal.applyMetadata(to: &file, downloads: [original]))
        file.infoHash = source.hash
        file.fileName = original.fileName
        XCTAssertFalse(proposal.applyMetadata(to: &file, downloads: [original]))
        XCTAssertNil(file.itemID)
    }

    func testRegularDownloadsAlwaysOvertakeQueuedCopiesAndBothLanesKeepFIFOOrder() {
        var upgrade = F.download(state: .queued)
        upgrade.episodeUpgradeOf = UUID()
        var secondCopy = F.download(state: .queued)
        secondCopy.episodeUpgradeOf = UUID()
        var ordinary = F.download(state: .queued)
        let second = F.download(state: .queued)
        // An ordinary download of an already-owned cloud file is still ordinary.
        ordinary.cloudFile = LibraryCloudLocator(kind: .torrent, item: "12", file: "1")
        let items = [F.download(), upgrade, ordinary, secondCopy, second]
        XCTAssertEqual(EpisodeAutomationQueue.nextQueued(in: items)?.id, ordinary.id)
        ordinary.state = .paused
        XCTAssertEqual(EpisodeAutomationQueue.nextQueued(in: [upgrade, ordinary, second])?.id, second.id)
        XCTAssertEqual(EpisodeAutomationQueue.nextQueued(in: [ordinary, upgrade, secondCopy])?.id, upgrade.id)
        XCTAssertNil(EpisodeAutomationQueue.nextQueued(in: [ordinary, F.download(), F.download(state: .failed)]))
    }

    func testPrioritySurvivesPersistenceAndMissingLegacyMarkerDecodesAsNormal() throws {
        var copy = F.download(state: .queued)
        copy.episodeUpgradeOf = UUID()
        let normal = F.download(state: .queued)
        let legacy = try JSONEncoder().encode(normal)
        XCTAssertFalse(String(decoding: legacy, as: UTF8.self).contains("episodeUpgradeOf"))
        XCTAssertNil(try JSONDecoder().decode(DownloadItem.self, from: legacy).episodeUpgradeOf)
        let payload = try JSONEncoder().encode([copy, normal])
        let restored = try JSONDecoder().decode([DownloadItem].self, from: payload)
        XCTAssertEqual(restored.first?.episodeUpgradeOf, copy.episodeUpgradeOf)
        XCTAssertEqual(EpisodeAutomationQueue.nextQueued(in: restored)?.id, normal.id)
    }
}
