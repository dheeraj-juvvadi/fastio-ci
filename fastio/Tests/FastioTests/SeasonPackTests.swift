import XCTest
@testable import Fastio

// Wave B: season-pack next episode. Deterministic fixtures only: no live
// network, accounts, daemon or app state. TorBox and addons are stubbed.

// MARK: - Picker, keys and link cache

@MainActor
final class SeasonPackPickerTests: XCTestCase {
    private var folder: URL!
    private let packHash = String(repeating: "1", count: 40)
    private let first = DebridFile(id: 51, name: "Show.S01E01.mkv", sizeBytes: 800)
    private let second = DebridFile(id: 8, name: "Season 01/E02.mkv", sizeBytes: 500)
    private let sample = DebridFile(id: 1, name: "samples/Show.S01E02.mkv", sizeBytes: 10)

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("season-pack-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        StoreLocation.overrideDirectory = folder
    }

    override func tearDown() async throws {
        StoreLocation.overrideDirectory = nil
        try? FileManager.default.removeItem(at: folder)
    }

    func testStrictPickerTrustsAnAgreeingIndexAndOverridesADriftedOne() {
        let files = [second, sample, first]
        XCTAssertEqual(DebridFilePicker.episodeFile(files: files, fileIdx: 51, season: 1, episode: 1), first)
        // The index names E02 while the pack has a file tagged E01.
        XCTAssertEqual(DebridFilePicker.episodeFile(files: files, fileIdx: 8, season: 1, episode: 1, sizeBytes: 500), first)
        // Positional fallback (no file has ID 2) that names another episode.
        XCTAssertEqual(DebridFilePicker.episodeFile(files: files, fileIdx: 2, season: 1, episode: 2), second)
        // A sample is never the indexed choice.
        XCTAssertEqual(DebridFilePicker.episodeFile(files: files, fileIdx: 1, season: 1, episode: 2), second)
        // No file is tagged with the requested episode (absolute numbering): the index stands.
        XCTAssertEqual(DebridFilePicker.episodeFile(files: files, fileIdx: 8, season: 1, episode: 14), second)
        XCTAssertEqual(DebridFilePicker.episodeFile(files: files, fileIdx: -1, season: 1, episode: 1), first)
        XCTAssertNil(DebridFilePicker.episodeFile(files: files, fileIdx: 80, season: 1, episode: 3, sizeBytes: 800))
    }

    func testLegacySelectStaysLenientForDownloadsAndDaemonReResolve() {
        let a = DebridFile(id: 5, name: "Show A.mkv", sizeBytes: 800)
        let b = DebridFile(id: 6, name: "Show B.mkv", sizeBytes: 740)
        XCTAssertEqual(DebridFilePicker.select(files: [a, b], fileIdx: nil, season: 1, episode: 2), a)
        XCTAssertNil(DebridFilePicker.episodeFile(files: [a, b], fileIdx: nil, season: 1, episode: 2))
        XCTAssertNil(DebridFilePicker.episodeFile(files: [a, a], fileIdx: nil, season: 1, episode: 2))
        let e1 = DebridFile(id: 1, name: "Show.S01E01.mkv", sizeBytes: 800)
        let e2 = DebridFile(id: 2, name: "Show.S01E02.mkv", sizeBytes: 700)
        XCTAssertEqual(DebridFilePicker.select(files: [e1, e2], fileIdx: 2, season: 1, episode: 1), e1)
        XCTAssertEqual(DebridFilePicker.select(files: [e1, e2], fileIdx: nil, season: nil, episode: nil, sizeBytes: 700), e2)
    }

    func testSingleTitleWithSmallExtrasPlaysAndFilenameResolvesAmbiguity() async {
        let main = DebridFile(id: 5, name: "Show.mkv", sizeBytes: 800)
        let extra = DebridFile(id: 6, name: "Behind the scenes.mkv", sizeBytes: 130)
        let trailer = DebridFile(id: 7, name: "Show-sample.mkv", sizeBytes: 10)
        XCTAssertEqual(DebridFilePicker.episodeFile(files: [trailer, extra, main], fileIdx: nil, season: 1, episode: 2), main)
        let large = DebridFile(id: 6, name: "Other.mkv", sizeBytes: 300)
        XCTAssertNil(DebridFilePicker.episodeFile(files: [large, main], fileIdx: nil, season: 1, episode: 2))

        let other = DebridFile(id: 9, name: "Another.S01E02.mkv")
        let files = [DebridFile(id: 8, name: "Season 01/E02.mkv"), other]
        XCTAssertNil(DebridFilePicker.episodeFile(files: files, fileIdx: nil, season: 1, episode: 2))
        XCTAssertEqual(DebridFilePicker.episodeFile(files: files, fileIdx: nil, season: 1, episode: 2,
                                                    filename: "another.S01E02.MKV"), other)
        let resolved = await DebridFilePicker.resolve(files: files, fileIdx: nil, season: 1, episode: 2,
                                                      filename: "dir/Another.S01E02.mkv")
        XCTAssertEqual(resolved, other)
    }

    func testSamplesUseDedicatedMarkersOrSizeAndTitlesSurvive() {
        let titles = ["The Sample Collector.mkv", "Free.Samples.2024.mkv", "Sample_Collector.mkv"]
        let markers = ["Sample/Feature.mkv", "Show-sample.mkv", "Show.sample.1080p.mkv",
                       "Feature/Sample/Show.mkv", "sample.mkv"]
        for size in [nil, 80] as [Int64?] {
            let files = (titles + markers).enumerated().map { DebridFile(id: $0.offset, name: $0.element, sizeBytes: size) }
            let main = DebridFile(id: 200, name: "The.Sample.Collector.mkv", sizeBytes: 800)
            let large = DebridFile(id: 201, name: "Feature.large-sample.mkv", sizeBytes: 81)
            XCTAssertEqual(DebridFilePicker.playableVideos(in: files + [main, large]).map(\.id), [0, 1, 2, 200, 201])
            if size == nil {
                XCTAssertEqual(DebridFilePicker.playableVideos(in: files).map(\.id), [0, 1, 2])
            }
        }
        // CloudLibrary's name-only check is unchanged (it still flags this title;
        // only the size-aware playback check lets it through).
        XCTAssertTrue(DebridFilePicker.isSample("Show/Sample/clip.mkv"))
        XCTAssertTrue(DebridFilePicker.isSample("The.Sample.Collector.mkv"))
    }

    func testEpisodeTagsIgnoreResolutionsAndMarkCombinedFiles() {
        func tag(_ name: String) -> [Int]? {
            DebridFilePicker.episodeTag(in: name).map { [$0.season, $0.episode, $0.combined ? 1 : 0] }
        }
        XCTAssertEqual(tag("Season 01/E02.mkv"), [1, 2, 0])
        XCTAssertEqual(tag("Show.1x02.mkv"), [1, 2, 0])
        XCTAssertEqual(tag("Show.S01E02.1920x1080.mkv"), [1, 2, 0])
        XCTAssertEqual(tag("Show.S01E02-720p.mkv"), [1, 2, 0])
        XCTAssertEqual(tag("Show.S01E02 - Title.mkv"), [1, 2, 0])
        XCTAssertNil(tag("Movie.1920x1080.mkv"))
        XCTAssertNil(tag("E02.mkv"))
        for name in ["Show.S01E02E03.mkv", "Show.S01E02-E03.mkv", "Show.1x2-3.mkv", "Show.S01E02.S01E03.mkv"] {
            XCTAssertEqual(DebridFilePicker.episodeTag(in: name)?.combined, true, name)
        }
    }

    func testNegativeIDsNeverSelectKeyOrStore() async {
        let invalid = DebridFile(id: -1, name: "Show.S01E01.mkv", sizeBytes: 800)
        XCTAssertNil(DebridFilePicker.episodeFile(files: [invalid], fileIdx: -1, season: nil, episode: nil, sizeBytes: 800))
        XCTAssertNil(DebridFilePicker.episodeFile(files: [invalid], fileIdx: nil, season: 1, episode: 1))
        XCTAssertEqual(DebridResolveKey.make(hash: packHash, fileIdx: -1, season: 1, episode: 1),
                       DebridResolveKey.make(hash: packHash, fileIdx: nil, season: 1, episode: 1))
        XCTAssertNil(Stream(infoHash: packHash, fileIdx: -1).debridFileIdx)
        XCTAssertEqual(Stream(infoHash: packHash, fileIdx: 0).debridFileIdx, 0)
        let cache = DebridLinkCache()
        await cache.store(DebridLinkEntry(torrentID: "t", fileID: -1, url: "https://media.invalid/x", mintedAt: Date()), for: "k")
        let stored = await cache.entry(for: "k")
        XCTAssertNil(stored)
    }

    func testEpisodeKeysNameTheEpisodeAndMovieKeysAreUnchanged() {
        XCTAssertNotEqual(DebridResolveKey.make(hash: packHash, fileIdx: 0, season: 1, episode: 1),
                          DebridResolveKey.make(hash: packHash, fileIdx: 0, season: 1, episode: 2))
        XCTAssertEqual(DebridResolveKey.make(hash: packHash.uppercased(), fileIdx: 3, season: 1, episode: 2, account: "a"),
                       "a/\(packHash)|s1e2|3|f3")
        XCTAssertEqual(DebridResolveKey.make(hash: packHash, fileIdx: nil, season: 1, episode: 2), "\(packHash)|s1e2|auto|f3")
        XCTAssertEqual(DebridResolveKey.make(hash: packHash, fileIdx: 3, season: nil, episode: nil), "\(packHash)|3|f2")
        XCTAssertEqual(DebridResolveKey.make(hash: packHash, fileIdx: nil, season: nil, episode: nil), "\(packHash)|auto|f2")
    }

    func testLegacyEpisodeEntriesNeedProofOfTheSameEpisode() async {
        let cache = DebridLinkCache()
        let fresh = Date()
        let byID = DebridLinkEntry(torrentID: "legacy", fileID: 51, url: "https://media.invalid/a", mintedAt: fresh)
        await cache.store(byID, for: "\(packHash)|51|f2")
        await cache.store(byID, for: "\(packHash)|8|f2")
        let matching = await cache.entry(for: DebridResolveKey.make(hash: packHash, fileIdx: 51, season: 1, episode: 1),
                                         playbackKey: "show:1:1")
        let mismatched = await cache.entry(for: DebridResolveKey.make(hash: packHash, fileIdx: 8, season: 1, episode: 1),
                                           playbackKey: "show:1:1")
        XCTAssertEqual(matching?.fileID, 51)
        XCTAssertNil(mismatched)

        let keyed = DebridLinkEntry(torrentID: "legacy", fileID: 3, url: "https://media.invalid/b", mintedAt: fresh,
                                    playbackKey: "show:1:2")
        await cache.store(keyed, for: "acct/\(packHash)|3|f2")
        let sameEpisode = await cache.entry(for: DebridResolveKey.make(hash: packHash, fileIdx: 3, season: 1, episode: 2,
                                                                      account: "acct"), playbackKey: "show:1:2")
        let otherEpisode = await cache.entry(for: DebridResolveKey.make(hash: packHash, fileIdx: 3, season: 1, episode: 3,
                                                                       account: "acct"), playbackKey: "show:1:3")
        let noIdentity = await cache.entry(for: DebridResolveKey.make(hash: packHash, fileIdx: 3, season: 1, episode: 2,
                                                                     account: "acct"))
        XCTAssertEqual(sameEpisode?.url, keyed.url)
        XCTAssertNil(otherEpisode)
        XCTAssertNil(noIdentity)

        await cache.store(byID, for: "\(packHash)|s1e4|f2")
        let unindexed = await cache.entry(for: DebridResolveKey.make(hash: packHash, fileIdx: nil, season: 1, episode: 4))
        XCTAssertEqual(unindexed?.fileID, 51)
    }

    func testLinkEntrySizeRoundTripsAndOlderFilesStillDecode() throws {
        let old = try JSONDecoder().decode(DebridLinkEntry.self, from: Data(
            #"{"torrentID":"1","fileID":2,"url":"https://media.invalid/x","mintedAt":0}"#.utf8))
        XCTAssertNil(old.sizeBytes)
        let entry = DebridLinkEntry(torrentID: "1", fileID: 2, url: "https://media.invalid/x", mintedAt: Date(),
                                    playbackKey: "show:1:2", sizeBytes: 500)
        let decoded = try JSONDecoder().decode(DebridLinkEntry.self, from: JSONEncoder().encode(entry))
        XCTAssertEqual(decoded.sizeBytes, 500)
    }

    func testByteCacheKeysNameOneFile() {
        XCTAssertEqual(SeasonPackKeys.byteCacheKey(hash: packHash, torrentID: "t", fileID: 8, sizeBytes: 500, account: "a"),
                       "\(packHash)/-/500")
        let digest = SeasonPackKeys.byteCacheKey(hash: packHash, torrentID: "t", fileID: 8, sizeBytes: nil, account: "a")
        XCTAssertNotNil(digest.range(of: #"^[0-9a-f]{64}/8/-$"#, options: .regularExpression))
        XCTAssertNotEqual(digest, SeasonPackKeys.byteCacheKey(hash: packHash, torrentID: "t", fileID: 9, sizeBytes: nil, account: "a"))
        XCTAssertNotEqual(digest, SeasonPackKeys.byteCacheKey(hash: packHash, torrentID: "t", fileID: 8, sizeBytes: nil, account: "b"))
        XCTAssertTrue(SeasonPackKeys.isFileAgnostic("\(packHash)/-/-"))
        XCTAssertFalse(SeasonPackKeys.isFileAgnostic("\(packHash)/-/500"))
        XCTAssertFalse(SeasonPackKeys.isFileAgnostic("\(packHash)/3/-"))
        XCTAssertFalse(SeasonPackKeys.isFileAgnostic(nil))
    }
}

// MARK: - Pack next file

final class DebridEpisodePackTests: XCTestCase {
    private let packHash = String(repeating: "1", count: 40)
    private let first = DebridFile(id: 51, name: "Show.S01E01.mkv", sizeBytes: 800)
    private let second = DebridFile(id: 8, name: "Season 01/E02.mkv", sizeBytes: 500)
    private let sample = DebridFile(id: 1, name: "samples/Show.S01E02.mkv", sizeBytes: 10)

    private func plan(episode: Int = 2, season: Int = 1) -> NextEpisodePlan {
        NextEpisodePlan(videoID: "show:\(season):\(episode)", season: season, episode: episode, title: "Show",
            itemID: "show", mediaType: "series", playbackKey: "show:\(season):\(episode)", addonManifests: [],
            previousSeason: 1, previousEpisode: 1)
    }

    private func pack(_ files: [DebridFile], playing: Int = 51) -> DebridEpisodePack {
        DebridEpisodePack(hash: packHash, torrentID: "123", account: "account", files: files, playingFileID: playing)
    }

    func testFindsTheUniqueStandaloneNextFileByProviderID() async {
        let entries = [second, sample, first]
        let forward = await pack(entries).nextFile(for: plan(), account: "account")
        let reversed = await pack(entries.reversed()).nextFile(for: plan(), account: "account")
        XCTAssertEqual(forward, second)
        XCTAssertEqual(reversed, second)
        let nextSeason = DebridFile(id: 56, name: "Season02/E01.mkv")
        let crossing = await pack(entries + [nextSeason]).nextFile(for: plan(episode: 1, season: 2), account: "account")
        XCTAssertEqual(crossing, nextSeason)
    }

    func testMakesNoGuessForOtherAccountsMissingAmbiguousOrSpecialFiles() async {
        let entries = [second, sample, first]
        let cases: [(DebridEpisodePack, NextEpisodePlan, String)] = [
            (pack(entries), plan(episode: 3), "account"),
            (pack(entries), plan(episode: 0), "account"),
            (pack(entries), plan(season: 0), "account"),
            (pack(entries + [DebridFile(id: 79, name: "Show.1x02.Alt.mkv")]), plan(), "account"),
            (pack(entries + [DebridFile(id: 8, name: "Readme.txt")]), plan(), "account"),
            (pack(entries, playing: 8), plan(), "account"),
            (pack(entries), plan(), "different"),
        ]
        for (index, item) in cases.enumerated() {
            let file = await item.0.nextFile(for: item.1, account: item.2)
            XCTAssertNil(file, "case \(index)")
        }
    }

    func testCombinedFilesNeverOfferASeparateAdvance() async {
        for name in ["Show.S01E02E03.mkv", "Show.S01E02-E03.mkv", "Show.1x2-3.mkv", "Show.S01E02.S01E03.mkv"] {
            let combined = DebridFile(id: 92, name: name)
            let file = await pack([first, combined]).nextFile(for: plan(), account: "account")
            XCTAssertNil(file, name)
        }
        let playing = DebridFile(id: 51, name: "Show.S01E01-E02.mkv")
        let file = await pack([playing, second]).nextFile(for: plan(), account: "account")
        XCTAssertNil(file)
    }

    func testPackStreamIsAFileSpecificSourceIdentity() {
        let p = pack([first, second])
        let a = p.stream(for: second, bingeGroup: "release")
        XCTAssertEqual(a.infoHash, packHash)
        XCTAssertNil(a.url)
        XCTAssertEqual(a.behaviorHints?.filename, second.name)
        XCTAssertEqual(a.exactSizeBytes, 500)
        XCTAssertEqual(a.behaviorHints?.bingeGroup, "release")
        let scope = PlaybackSourceAttempt.Scope(profile: UUID(), account: nil, resolverAccount: "account")
        XCTAssertNotEqual(PlaybackSourceAttempt(a, scope: scope), PlaybackSourceAttempt(p.stream(for: first), scope: scope))
        XCTAssertEqual(p.linkKey(for: plan()), DebridResolveKey.make(hash: packHash, fileIdx: nil, season: 1, episode: 2,
                                                                      account: "account"))
        XCTAssertEqual(p.byteCacheKey(for: second), "\(packHash)/-/500")
        XCTAssertEqual(p.playing(second).playingFileID, 8)
    }
}

// MARK: - Advance controller (stubbed TorBox, daemon and budget)

private actor PackRecorder {
    var reads = 0
    var mints: [Int] = []
    var preMints: [String] = []
    var warms: [String] = []
    func read() { reads += 1 }
    func mint(_ id: Int) { mints.append(id) }
    func preMint(_ id: Int, refresh: Bool) { preMints.append("\(id)\(refresh ? "r" : "")") }
    func warm(_ key: String) { warms.append(key) }
}

@MainActor
private final class AdvanceWorld {
    var account: String? = "acct"
    var scope: PlaybackSourceAttempt.Scope
    var excluded = false
    var torrentHash: String?
    var readDelay: Duration = .zero
    var failMint = false
    var accountAfterMint: String??
    let recorder = PackRecorder()
    let cache: DebridLinkCache
    let files: [DebridFile]

    init(scope: PlaybackSourceAttempt.Scope, hash: String, files: [DebridFile], cache: DebridLinkCache) {
        self.scope = scope
        self.torrentHash = hash
        self.files = files
        self.cache = cache
    }

    /// Strong captures: a test may drop its last use of the world while the
    /// advance still calls these. The world never holds the advance: no cycle.
    func dependencies() -> SeasonPackAdvance.Dependencies {
        let recorder = recorder, cache = cache, files = files
        return SeasonPackAdvance.Dependencies(
            account: { [self] in self.account },
            currentScope: { [self] in self.scope },
            torrent: { [self] id in
                await recorder.read()
                let (delay, hash) = await MainActor.run { (self.readDelay, self.torrentHash) }
                if delay > .zero { try? await Task.sleep(for: delay) }
                return DebridTorrent(id: id, name: "pack", hash: hash, status: .completed, progress: 1, files: files)
            },
            mint: { [self] torrentID, fileID in
                await recorder.mint(fileID)
                let (fail, next) = await MainActor.run { (self.failMint, self.accountAfterMint) }
                if let next { await MainActor.run { self.account = next } }
                if fail { throw DebridError.api(message: "fixture") }
                return URL(string: "https://media.invalid/pack/\(torrentID)/\(fileID)")!
            },
            preMint: { key, torrentID, fileID, playbackKey, refresh in
                await recorder.preMint(fileID, refresh: refresh)
                let entry = DebridLinkEntry(torrentID: torrentID, fileID: fileID,
                    url: "https://media.invalid/pre/\(fileID)", mintedAt: Date(), playbackKey: playbackKey)
                await cache.store(entry, for: key)
                return entry
            },
            warm: { key, _, _, _ in
                await recorder.warm(key)
                return true
            },
            excludes: { [self] _, _ in self.excluded },
            linkCache: cache,
            now: { Date() }
        )
    }
}

@MainActor
final class SeasonPackAdvanceTests: XCTestCase {
    private var folder: URL!
    private let packHash = String(repeating: "a", count: 40)
    private let files = [DebridFile(id: 8, name: "Series.S01E02.mkv", sizeBytes: 500),
                         DebridFile(id: 99, name: "Series.S01E03.mkv", sizeBytes: 600),
                         DebridFile(id: 51, name: "Series.S01E01.mkv", sizeBytes: 800)]
    private var scope: PlaybackSourceAttempt.Scope!
    private var plan: NextEpisodePlan!
    private var identity: PlaybackIdentity!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("season-advance-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        StoreLocation.overrideDirectory = folder
        scope = PlaybackSourceAttempt.Scope(profile: UUID(), account: "user", resolverAccount: "acct")
        let videos = [Video(id: "one", season: 1, episode: 1), Video(id: "two", season: 1, episode: 2),
                      Video(id: "three", season: 1, episode: 3), Video(id: "four", season: 2, episode: 1)]
        let item = MediaItem(id: "series", type: .series, name: "Series", videos: videos)
        plan = try XCTUnwrap(NextEpisodePlan.make(videos: videos, matchingID: "one", season: 1, episode: 1,
                                                  item: item, manifests: ["https://addon.invalid/manifest.json"]))
        identity = PlaybackIdentity(itemID: item.id, mediaType: .series, title: item.name, season: 1, episode: 1,
                                    resumeSeconds: 0, nextEpisode: plan,
                                    sourceAttempt: PlaybackSourceAttempt(Stream(infoHash: packHash, fileIdx: 51), scope: scope))
    }

    override func tearDown() async throws {
        StoreLocation.overrideDirectory = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private func world() -> AdvanceWorld {
        AdvanceWorld(scope: scope, hash: packHash, files: files, cache: DebridLinkCache())
    }

    private func eventually(_ condition: @escaping () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("condition not reached", file: file, line: line)
    }

    func testLookupUsesTheAddListThenReadsAnUnknownPackOnce() async throws {
        let w = world()
        let advance = SeasonPackAdvance(dependencies: w.dependencies())
        advance.prepare(identity: identity, hash: packHash.uppercased(), torrentID: "6543", fileID: 51, files: files, scope: scope)
        let chosen = await advance.awaitChoice(for: plan, scope: scope)
        XCTAssertEqual(chosen?.file.id, 8)
        XCTAssertEqual(advance.reason(for: plan, scope: scope), .samePack)
        var reads = await w.recorder.reads
        XCTAssertEqual(reads, 0)

        // The next episode of the same pack: remembered list, no read.
        advance.reset()
        XCTAssertNil(advance.choice)
        advance.prepare(identity: identity, hash: packHash, torrentID: "6543", fileID: 51, files: nil, scope: scope)
        let again = await advance.awaitChoice(for: plan, scope: scope)
        XCTAssertEqual(again?.file.id, 8)
        reads = await w.recorder.reads
        XCTAssertEqual(reads, 0)

        // A fresh player has to read it once.
        let other = SeasonPackAdvance(dependencies: w.dependencies())
        other.prepare(identity: identity, hash: packHash, torrentID: "6543", fileID: 51, files: nil, scope: scope)
        let read = await other.awaitChoice(for: plan, scope: scope)
        XCTAssertEqual(read?.file.id, 8)
        reads = await w.recorder.reads
        XCTAssertEqual(reads, 1)
    }

    func testAnotherTorrentHashOrNoTorBoxMeansNoChoice() async {
        let w = world()
        w.torrentHash = String(repeating: "b", count: 40)
        let advance = SeasonPackAdvance(dependencies: w.dependencies())
        advance.prepare(identity: identity, hash: packHash, torrentID: "6543", fileID: 51, files: nil, scope: scope)
        let mismatched = await advance.awaitChoice(for: plan, scope: scope)
        XCTAssertNil(mismatched)

        let noTorBox = world()
        noTorBox.account = nil
        let idle = SeasonPackAdvance(dependencies: noTorBox.dependencies())
        idle.prepare(identity: identity, hash: packHash, torrentID: "6543", fileID: 51, files: files, scope: scope)
        XCTAssertFalse(idle.isLookingUp)
        let none = await idle.awaitChoice(for: plan, scope: scope)
        XCTAssertNil(none)

        // A playback from another scope (profile or TorBox key) never prepares.
        var foreign = identity!
        foreign.sourceAttempt = PlaybackSourceAttempt(Stream(infoHash: packHash, fileIdx: 51),
            scope: PlaybackSourceAttempt.Scope(profile: UUID(), account: "user", resolverAccount: "acct"))
        let guarded = SeasonPackAdvance(dependencies: world().dependencies())
        guarded.prepare(identity: foreign, hash: packHash, torrentID: "6543", fileID: 51, files: files, scope: scope)
        let foreignChoice = await guarded.awaitChoice(for: plan, scope: scope)
        XCTAssertNil(foreignChoice)
    }

    func testScopeAccountRejectionAndResetInvalidateTheChoice() async {
        let w = world()
        let advance = SeasonPackAdvance(dependencies: w.dependencies())
        advance.prepare(identity: identity, hash: packHash, torrentID: "6543", fileID: 51, files: files, scope: scope)
        _ = await advance.awaitChoice(for: plan, scope: scope)
        XCTAssertNotNil(advance.ready(for: plan, scope: scope))
        let otherProfile = PlaybackSourceAttempt.Scope(profile: UUID(), account: "user", resolverAccount: "acct")
        XCTAssertNil(advance.ready(for: plan, scope: otherProfile))
        XCTAssertNil(advance.ready(for: plan.following!, scope: scope))
        w.account = "other"
        XCTAssertNil(advance.ready(for: plan, scope: scope))
        w.account = "acct"
        w.excluded = true
        XCTAssertNil(advance.ready(for: plan, scope: scope))
        XCTAssertNil(advance.reason(for: plan, scope: scope))
        w.excluded = false
        XCTAssertNotNil(advance.ready(for: plan, scope: scope))

        // A profile switch while the pack is being read discards the result.
        let slow = world()
        slow.readDelay = .milliseconds(60)
        let switching = SeasonPackAdvance(dependencies: slow.dependencies())
        switching.prepare(identity: identity, hash: packHash, torrentID: "6543", fileID: 51, files: nil, scope: scope)
        XCTAssertTrue(switching.isLookingUp)
        slow.scope = otherProfile
        let late = await switching.awaitChoice(for: plan, scope: scope)
        XCTAssertNil(late)
        XCTAssertNil(switching.choice)

        // A new playback generation discards a late lookup.
        let resetWorld = world()
        resetWorld.readDelay = .milliseconds(60)
        let resetting = SeasonPackAdvance(dependencies: resetWorld.dependencies())
        resetting.prepare(identity: identity, hash: packHash, torrentID: "6543", fileID: 51, files: nil, scope: scope)
        resetting.reset()
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(resetting.choice)
        XCTAssertFalse(resetting.isLookingUp)
    }

    func testLinkReusesOnlyAFreshLinkForTheExactFileAndMintsOtherwise() async throws {
        let w = world()
        let advance = SeasonPackAdvance(dependencies: w.dependencies())
        advance.prepare(identity: identity, hash: packHash, torrentID: "6543", fileID: 51, files: files, scope: scope)
        let chosen = await advance.awaitChoice(for: plan, scope: scope)
        let choice = try XCTUnwrap(chosen)
        let key = choice.pack.linkKey(for: plan)

        let cached = DebridLinkEntry(torrentID: "6543", fileID: 8, url: "https://media.invalid/cached", mintedAt: Date(),
                                     playbackKey: plan.playbackKey)
        await w.cache.store(cached, for: key)
        let reused = try await advance.link(for: choice)
        XCTAssertEqual(reused.url, cached.url)
        var mints = await w.recorder.mints
        XCTAssertEqual(mints, [])

        // Another file under the same key (a by-name zero-wait pick) is replaced.
        await w.cache.store(DebridLinkEntry(torrentID: "6543", fileID: 99, url: "https://media.invalid/wrong",
                                            mintedAt: Date(), playbackKey: plan.playbackKey), for: key)
        let minted = try await advance.link(for: choice)
        XCTAssertEqual(minted.fileID, 8)
        XCTAssertEqual(minted.sizeBytes, 500)
        XCTAssertEqual(minted.playbackKey, plan.playbackKey)
        let stored = await w.cache.entry(for: key, playbackKey: plan.playbackKey)
        XCTAssertEqual(stored?.url, "https://media.invalid/pack/6543/8")
        mints = await w.recorder.mints
        XCTAssertEqual(mints, [8])

        // The TorBox key changes during the mint: nothing is stored.
        await w.cache.store(DebridLinkEntry(torrentID: "6543", fileID: 8, url: "https://media.invalid/old",
                                            mintedAt: .distantPast, playbackKey: plan.playbackKey), for: key)
        w.accountAfterMint = .some("other")
        do {
            _ = try await advance.link(for: choice)
            XCTFail("A changed TorBox account must not keep the mint.")
        } catch DebridError.torboxKeyRemoved {}
        let kept = await w.cache.entry(for: key, playbackKey: plan.playbackKey)
        XCTAssertEqual(kept?.url, "https://media.invalid/old")
    }

    func testPrewarmPreMintsTwoFilesWarmsTheFirstOnceAndRespectsTheRecheckWindow() async throws {
        let w = world()
        let advance = SeasonPackAdvance(dependencies: w.dependencies())
        advance.prepare(identity: identity, hash: packHash, torrentID: "6543", fileID: 51, files: files, scope: scope)
        _ = await advance.awaitChoice(for: plan, scope: scope)
        advance.prewarm(for: plan, scope: scope, durationSeconds: 2400)
        // Pre-mint of file 8, its warm, then pre-mint of file 99.
        await eventually { await (w.recorder.preMints.count, w.recorder.warms.count) == (2, 1) }
        let preMints = await w.recorder.preMints
        let warms = await w.recorder.warms
        XCTAssertEqual(preMints, ["8", "99"])
        XCTAssertEqual(warms, ["\(packHash)/-/500"])

        advance.prewarm(for: plan, scope: scope, durationSeconds: 2400)
        try await Task.sleep(for: .milliseconds(50))
        let repeated = await (w.recorder.preMints.count, w.recorder.warms.count)
        XCTAssertEqual(repeated.0, 2)
        XCTAssertEqual(repeated.1, 1)

        // A new generation with fresh links: no budget spent, the same warm is not repeated.
        advance.reset()
        advance.prepare(identity: identity, hash: packHash, torrentID: "6543", fileID: 51, files: files, scope: scope)
        _ = await advance.awaitChoice(for: plan, scope: scope)
        advance.prewarm(for: plan, scope: scope, durationSeconds: 2400)
        try await Task.sleep(for: .milliseconds(80))
        let after = await (w.recorder.preMints.count, w.recorder.warms.count)
        XCTAssertEqual(after.0, 2)
        XCTAssertEqual(after.1, 1)

        // No choice (rejected file): nothing at all.
        let idle = world()
        idle.excluded = true
        let blocked = SeasonPackAdvance(dependencies: idle.dependencies())
        blocked.prepare(identity: identity, hash: packHash, torrentID: "6543", fileID: 51, files: files, scope: scope)
        _ = await blocked.awaitChoice(for: plan, scope: scope)
        blocked.prewarm(for: plan, scope: scope, durationSeconds: 2400)
        try await Task.sleep(for: .milliseconds(50))
        let none = await (idle.recorder.preMints.count, idle.recorder.warms.count)
        XCTAssertEqual(none.0, 0)
        XCTAssertEqual(none.1, 0)
    }

    func testFallbackIsTakenOnceAndOnlyInItsScope() {
        let advance = SeasonPackAdvance(dependencies: world().dependencies())
        advance.armFallback(plan: plan, prior: nil, scope: scope)
        XCTAssertEqual(advance.takeFallback(scope: scope)?.plan, plan)
        XCTAssertNil(advance.takeFallback(scope: scope))
        advance.armFallback(plan: plan, prior: nil, scope: scope)
        XCTAssertNil(advance.takeFallback(scope: PlaybackSourceAttempt.Scope(profile: nil, account: nil, resolverAccount: "x")))
        XCTAssertNil(advance.takeFallback(scope: scope))
        advance.armFallback(plan: plan, prior: nil, scope: scope)
        advance.reset()
        XCTAssertNil(advance.takeFallback(scope: scope))
    }

    func testPrefetcherReasonNamesSameReleaseOnlyWhenPreferred() {
        var hints = BehaviorHints()
        hints.bingeGroup = "release"
        let row = ScoredStream(stream: Stream(url: "https://media.invalid/x", behaviorHints: hints),
                               addonName: "Source", addonLogo: nil, addonID: UUID())
        let group = EpisodeReleaseGroup(stream: row.stream, provider: row.providerID)
        XCTAssertNotNil(group)
        var playback = PlaybackSettings()
        playback.upNext.preferGroup = true
        XCTAssertEqual(NextEpisodePrefetcher.reason(for: row, group: group, playback: playback), .sameRelease)
        XCTAssertEqual(NextEpisodePrefetcher.reason(for: row, group: nil, playback: playback), .bestMatch)
        playback.upNext.preferGroup = false
        XCTAssertEqual(NextEpisodePrefetcher.reason(for: row, group: group, playback: playback), .bestMatch)
    }
}

// MARK: - PlayerBridge end to end (fixture sessions, stubbed TorBox and addon)

@MainActor
final class SeasonPackPlaybackTests: XCTestCase {
    private var folder: URL!
    private var profile: Profile!
    private var addon: InstalledAddon!
    private var plan: NextEpisodePlan!
    private var saved: (debrid: DebridSettings, playback: PlaybackSettings, selection: StreamSelectionSettings)!
    private let torrentID = "6543"
    private var packHash = ""

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("season-e2e-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        saved = (Settings.shared.debrid, Settings.shared.playback, Settings.shared.streamSelection)
        StoreLocation.overrideDirectory = folder
        ResponseCache.diskDirectoryOverride = folder
        // A socket that does not exist: the user's own nvp daemon is never contacted.
        NvpDaemonClient.socketPathOverride = folder.appendingPathComponent("no-daemon.sock").path
        // Never start the real nvp binary: the stub cannot launch, so the
        // daemon reads as unavailable.
        let missing = folder.appendingPathComponent("no-nvp")
        NvpDaemonClient.spawnOverride = {
            let process = Process()
            process.executableURL = missing
            return process
        }
        await NvpDaemonClient.shared.resetForTests()
        await RateLimiter.shared.resetForTests()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        HTTP.sessionOverride = URLSession(configuration: config)
        profile = Profile(name: "Fixture", avatarEmoji: "F", avatarColorHex: "#123456")
        addon = InstalledAddon(name: "Fixture", manifestURL: "https://\(UUID()).invalid/manifest.json")
        Settings.shared.profiles = [profile]
        Settings.shared.perProfile = [profile.id.uuidString: ProfileData(addons: [addon])]
        Settings.shared.activateProfile(id: profile.id)
        var playback = PlaybackSettings()
        playback.embeddedPlayerEnabled = true
        // Deterministic request log: the pack prewarm is covered by SeasonPackAdvanceTests.
        playback.preloadNextEpisodeSources = false
        Settings.shared.playback = playback
        Settings.shared.streamSelection = StreamSelectionSettings()
        Settings.shared.debrid = DebridSettings(enabled: true, torboxAPIKey: "fixture-" + UUID().uuidString)
        packHash = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + "00000000"
        let videos = [Video(id: "one", title: "First", season: 1, episode: 1),
                      Video(id: "two", title: "Second", season: 1, episode: 2),
                      Video(id: "three", title: "Third", season: 1, episode: 3),
                      Video(id: "four", title: "Fourth", season: 2, episode: 1)]
        let item = MediaItem(id: "series-\(UUID())", type: .series, name: "Series", videos: videos)
        plan = try XCTUnwrap(NextEpisodePlan.make(videos: videos, matchingID: "one", season: 1, episode: 1,
                                                  item: item, manifests: [addon.manifestURL]))
        installFixture()
    }

    override func tearDown() async throws {
        HTTP.sessionOverride?.invalidateAndCancel()
        HTTP.sessionOverride = nil
        StubURLProtocol.uninstall()
        Settings.shared.debrid = saved.debrid
        Settings.shared.playback = saved.playback
        Settings.shared.streamSelection = saved.selection
        Settings.shared.flushPersistence()
        PersistenceWriter.shared.perform {}
        NvpDaemonClient.socketPathOverride = nil
        NvpDaemonClient.spawnOverride = nil
        await NvpDaemonClient.shared.resetForTests()
        ResponseCache.diskDirectoryOverride = nil
        StoreLocation.overrideDirectory = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private func installFixture(failingFile: String? = nil) {
        let packHash = self.packHash, id = torrentID
        let files = #"[{"id":8,"name":"Series.S01E02.mkv","size":500},{"id":99,"name":"Series.S01E03.mkv","size":600},{"id":51,"name":"Series.S01E01.mkv","size":800},{"id":3,"name":"Sample/Series.S01E02.mkv","size":5}]"#
        StubURLProtocol.install { request in
            let response: String
            switch request.url?.lastPathComponent ?? "" {
            case "checkcached": response = #"{"success":true,"data":["\#(packHash)"]}"#
            case "createtorrent": response = #"{"success":true,"data":{"torrent_id":\#(id),"hash":"\#(packHash)","files":\#(files)}}"#
            case "mylist": response = #"{"success":true,"data":{"id":\#(id),"hash":"\#(packHash)","files":\#(files)}}"#
            case "requestdl":
                let file = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?
                    .queryItems?.first { $0.name == "file_id" }?.value
                response = file != nil && file == failingFile
                    ? #"{"success":false,"detail":"fixture failure"}"#
                    : #"{"success":true,"data":"https://media.invalid/pack/\#(file ?? "missing")"}"#
            default:
                response = #"{"streams":[{"url":"https://media.invalid/discovered","behaviorHints":{"bingeGroup":"release"}}]}"#
            }
            return .init(body: Data(response.utf8))
        }
    }

    private func mintedFileIDs() -> [String] {
        StubURLProtocol.requests.filter { $0.url?.lastPathComponent == "requestdl" }.compactMap {
            $0.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?
                .queryItems?.first { $0.name == "file_id" }?.value
        }
    }

    private func requests(_ suffix: String) -> Int {
        StubURLProtocol.requests.filter { $0.url?.path.hasSuffix(suffix) == true }.count
    }

    private func addonPaths() -> [String?] {
        StubURLProtocol.requests.filter { $0.url?.path.hasPrefix("/stream/") == true }.map { $0.url?.path }
    }

    private func waitForEpisode(_ season: Int, _ episode: Int, in player: PlayerBridge,
                                after generation: UInt64 = 0) async throws {
        for _ in 0..<200 {
            if player.nowPlaying?.season == season, player.nowPlaying?.episode == episode,
               player.state == .buffering, player.playGeneration > generation { return }
            if case .failed = player.state { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("S\(season)E\(episode) did not reach the fixture player (state \(player.state)).")
    }

    private func session(_ player: PlayerBridge) throws -> EmbeddedPlaybackSession {
        try XCTUnwrap(player.activeSessionForTesting as? EmbeddedPlaybackSession)
    }

    private func finish(_ session: EmbeddedPlaybackSession) {
        session.handle("duration", 2400.0)
        session.handle("playback-restart", nil)
        session.handle("time-pos", 2399.0)
        session.handle("end-file", "eof")
    }

    private func startFirstEpisode(_ player: PlayerBridge) async throws {
        let source = PlayerBridge.PlaybackSource(addonBase: addon.manifestURL, type: "series", id: plan.itemID,
            season: 1, episode: 1, matchToken: nil, matchName: nil, providerID: addon.id.uuidString,
            nextEpisode: plan, durationSeconds: 2400)
        var hints = BehaviorHints()
        hints.bingeGroup = "release"
        hints.videoSize = 800
        player.play(stream: Stream(infoHash: packHash, fileIdx: 51, behaviorHints: hints), title: plan.title,
                    source: source, itemID: plan.itemID, mediaType: .series, season: 1, episode: 1)
        try await waitForEpisode(1, 1, in: player)
    }

    func testEpisodesAdvanceThroughTheSamePackWithoutAddonDiscovery() async throws {
        let player = PlayerBridge(sessionHooks: PlaybackTestHooks(events: AsyncStream { $0.finish() }))
        defer { player.stop() }
        try await startFirstEpisode(player)
        let firstGroup = player.nowPlaying?.releaseGroup
        XCTAssertNotNil(firstGroup)
        XCTAssertEqual(player.nowPlaying?.cacheKey, "\(packHash)/51/800")

        finish(try session(player))
        try await waitForEpisode(1, 2, in: player)
        XCTAssertEqual(player.nowPlaying?.resumeSeconds, 0)
        XCTAssertEqual(player.nowPlaying?.sizeBytes, 500)
        XCTAssertEqual(player.nowPlaying?.cacheKey, "\(packHash)/-/500")
        XCTAssertEqual(player.nowPlaying?.releaseGroup, firstGroup)
        XCTAssertEqual(player.nowPlaying?.nextEpisode?.episode, 3)

        finish(try session(player))
        try await waitForEpisode(1, 3, in: player)
        XCTAssertEqual(mintedFileIDs(), ["51", "8", "99"])
        XCTAssertEqual(requests("/createtorrent"), 1)
        XCTAssertEqual(requests("/mylist"), 0, "the added torrent's list is reused for every episode")
        XCTAssertEqual(addonPaths(), [])

        // The pack has no S02E01: discovery takes over at the season boundary.
        finish(try session(player))
        try await waitForEpisode(2, 1, in: player)
        XCTAssertEqual(addonPaths(), ["/stream/series/four.json"])
        XCTAssertEqual(mintedFileIDs(), ["51", "8", "99"])
    }

    func testAFailedPackStartupFallsBackToDiscoveryOnce() async throws {
        let player = PlayerBridge(sessionHooks: PlaybackTestHooks(events: AsyncStream { $0.finish() }))
        defer { player.stop() }
        try await startFirstEpisode(player)
        finish(try session(player))
        try await waitForEpisode(1, 2, in: player)
        let failing = try session(player)
        let generation = player.playGeneration
        // A clean-looking EOF before the first frame is a startup failure.
        failing.handle("end-file", "eof")
        try await waitForEpisode(1, 2, in: player, after: generation)
        XCTAssertFalse(try session(player) === failing)
        XCTAssertEqual(addonPaths(), ["/stream/series/two.json"])
        XCTAssertEqual(mintedFileIDs(), ["51", "8"])
    }

    func testAPackLinkThatCannotBeMintedUsesDiscovery() async throws {
        installFixture(failingFile: "8")
        let player = PlayerBridge(sessionHooks: PlaybackTestHooks(events: AsyncStream { $0.finish() }))
        defer { player.stop() }
        try await startFirstEpisode(player)
        finish(try session(player))
        try await waitForEpisode(1, 2, in: player)
        XCTAssertEqual(addonPaths(), ["/stream/series/two.json"])
        XCTAssertEqual(mintedFileIDs(), ["51", "8"])
    }

    func testAProfileSwitchBeforeNextLeavesThePackUnused() async throws {
        let player = PlayerBridge(sessionHooks: PlaybackTestHooks(events: AsyncStream { $0.finish() }))
        defer { player.stop() }
        try await startFirstEpisode(player)
        let other = Profile(name: "Other", avatarEmoji: "O", avatarColorHex: "#654321")
        Settings.shared.profiles = [profile, other]
        Settings.shared.perProfile[other.id.uuidString] = ProfileData(addons: [addon])
        Settings.shared.activateProfile(id: other.id)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(mintedFileIDs(), ["51"])
        XCTAssertEqual(addonPaths(), [])
        XCTAssertNil(player.nextEpisodeReason)
    }

    /// The viewer clicks Next in the last seconds and the episode reaches its
    /// natural end before that Next has started the next file. The end's
    /// `.idle` must not cancel the click (autoplay is off: only the click can
    /// advance, and Up next was dismissed by it).
    func testAClickedNextSurvivesTheNaturalEndThatFollowsIt() async throws {
        Settings.shared.playback.autoplayNextEpisode = false
        let player = PlayerBridge(sessionHooks: PlaybackTestHooks(events: AsyncStream { $0.finish() }))
        defer { player.stop() }
        try await startFirstEpisode(player)
        let first = try session(player)
        first.handle("duration", 2400.0)
        first.handle("playback-restart", nil)
        first.handle("time-pos", 2399.0)
        let id = try XCTUnwrap(first.playbackControlSample?.sessionID).uuidString
        first.handle("user-data/fastio-next", "play|" + id)
        first.handle("end-file", "eof")
        try await waitForEpisode(1, 2, in: player)
        XCTAssertEqual(mintedFileIDs(), ["51", "8"], "one mint for the clicked episode, none duplicated")
        XCTAssertEqual(addonPaths(), [])
    }

    /// Closing the player right after a click is not an ending: Next is
    /// cancelled and nothing is minted or played behind the viewer's back.
    func testClosingThePlayerAfterAClickedNextCancelsIt() async throws {
        Settings.shared.playback.autoplayNextEpisode = false
        let player = PlayerBridge(sessionHooks: PlaybackTestHooks(events: AsyncStream { $0.finish() }))
        defer { player.stop() }
        try await startFirstEpisode(player)
        let first = try session(player)
        first.handle("duration", 2400.0)
        first.handle("playback-restart", nil)
        first.handle("time-pos", 2399.0)
        let id = try XCTUnwrap(first.playbackControlSample?.sessionID).uuidString
        first.handle("user-data/fastio-next", "play|" + id)
        first.handle("end-file", "quit")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(player.state, .idle)
        XCTAssertNil(player.nowPlaying)
        XCTAssertEqual(mintedFileIDs(), ["51"])
        XCTAssertEqual(addonPaths(), [])
    }
}
