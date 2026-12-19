import XCTest
import UserNotifications
@testable import Fastio

// UserNotifications also exports a `LibraryItem`; pin the Fastio one.
private typealias LibraryItem = Fastio.LibraryItem

// Siri / Shortcuts / Spotlight / Play-notification handling. Everything here
// runs against fakes: no app bundle, no CoreSpotlight, no network.

private func ref(_ type: MediaType, _ id: String, _ s: Int? = nil, _ e: Int? = nil) -> TitleRef {
    TitleRef(type: type, id: id, season: s, episode: e)!
}

private func row(_ id: String, _ type: String = "series", s: Int? = nil, e: Int? = nil,
                 title: String = "Show", at: TimeInterval = 0) -> WatchHistoryEntry {
    WatchHistoryEntry(id: s == nil ? id : "\(id):\(s!):\(e!)", itemID: id, mediaType: type, title: title,
                      positionSeconds: 10, durationSeconds: 100,
                      updatedAt: Date(timeIntervalSince1970: 1_000_000 + at), season: s, episode: e)
}

@MainActor
private final class FakeActions: ShortcutActions {
    var hasProfile = true
    var continueList: [WatchHistoryEntry] = []
    var history: [WatchHistoryEntry] = []
    var downloads: Set<String> = []
    var resumable: Set<String> = []
    var log: [String] = []

    func continueRows() -> [WatchHistoryEntry] { continueList }
    func historyRows() -> [WatchHistoryEntry] { history }
    func mediaItem(for ref: TitleRef) -> MediaItem? { nil }
    func playDownload(_ ref: TitleRef, season: Int?, episode: Int?) -> Bool {
        let key = "\(ref.id):\(season.map(String.init) ?? "-"):\(episode.map(String.init) ?? "-")"
        guard downloads.contains(key) else { return false }
        log.append("download \(key)"); return true
    }
    func resume(_ entry: WatchHistoryEntry, item: MediaItem) async -> Bool {
        log.append("resume \(entry.id)"); return resumable.contains(entry.id)
    }
    func openTitle(_ item: MediaItem) { log.append("open \(item.type.rawValue)/\(item.id)") }
    func search(_ query: String) { log.append("search \(query)") }
    func openForYou() { log.append("forYou") }
}

final class ShortcutCommandTests: XCTestCase {
    func testTitleRefRejectsWhatALinkCouldNotCarry() {
        XCTAssertNotNil(TitleRef(type: .movie, id: "tt0816692"))
        XCTAssertNotNil(TitleRef(type: .series, id: "kitsu:123"))
        for bad in ["", ".", "..", "a/b", "x y", "https://e.invalid", "é", String(repeating: "a", count: 513)] {
            XCTAssertNil(TitleRef(type: .movie, id: bad), bad)
        }
        XCTAssertNil(TitleRef(type: .channel, id: "tt1"))
        XCTAssertNil(TitleRef(type: .series, id: "tt1", season: -1, episode: 1))
        XCTAssertEqual(TitleRef(stableID: "series/tt0944947"), ref(.series, "tt0944947"))
        XCTAssertNil(TitleRef(stableID: "tt0944947"))
        XCTAssertNil(TitleRef(stableID: "podcast/tt1"))
    }

    func testUserInfoRoundTripsEveryCommand() {
        let commands: [ShortcutCommand] = [
            .play(ref(.series, "tt0944947", 2, 5)), .play(ref(.movie, "tt0816692")),
            .playNext(nil), .playNext(ref(.series, "tmdb:1399")), .open(ref(.movie, "tt1")),
            .search("dune part two"), .openForYou
        ]
        for command in commands {
            XCTAssertEqual(ShortcutCommand(userInfo: command.userInfo), command)
        }
    }

    func testUserInfoRejectsForgedOrMalformedPayloads() {
        let bad: [[AnyHashable: Any]] = [
            [:], ["fastio.shortcut": "delete"], ["fastio.shortcut": "play"],
            ["fastio.shortcut": "play", "fastio.title": "movie/../../etc"],
            ["fastio.shortcut": "play", "fastio.title": "series/tt1", "fastio.season": -3],
            ["fastio.shortcut": "playNext", "fastio.title": "nope"],
            ["fastio.shortcut": "search", "fastio.query": "   \n "],
            ["fastio.shortcut": 7]
        ]
        for info in bad { XCTAssertNil(ShortcutCommand(userInfo: info), "\(info)") }
    }

    func testSearchQueryIsTrimmedFlattenedAndCapped() {
        XCTAssertEqual(ShortcutCommand.search(query: "  the\nbear "), .search("the bear"))
        XCTAssertNil(ShortcutCommand.search(query: " \t\n"))
        guard case .search(let long)? = ShortcutCommand.search(query: String(repeating: "x", count: 500)) else { return XCTFail() }
        XCTAssertEqual(long.count, ShortcutCommand.maxQueryLength)
    }

    func testSpotlightIdentifiersOpenTheTitlePage() {
        let id = ShortcutCommand.spotlightIdentifier(ref(.series, "tt0944947"))
        XCTAssertEqual(id, "fastio.title.series/tt0944947")
        XCTAssertEqual(ShortcutCommand(spotlightIdentifier: id), .open(ref(.series, "tt0944947")))
        XCTAssertNil(ShortcutCommand(spotlightIdentifier: "other.series/tt1"))
        XCTAssertNil(ShortcutCommand(spotlightIdentifier: "fastio.title.series/a b"))
    }
}

@MainActor
final class ShortcutRouterTests: XCTestCase {
    func testPlayPrefersDownloadThenRememberedSourceThenPage() async {
        let fake = FakeActions()
        let router = ShortcutRouter(actions: fake)
        fake.continueList = [row("tt1", s: 1, e: 3)]
        fake.downloads = ["tt1:1:3"]
        let downloaded = await router.perform(.play(ref(.series, "tt1")))
        XCTAssertEqual(downloaded, .playing(.download))
        XCTAssertEqual(fake.log, ["download tt1:1:3"])

        fake.downloads = []; fake.log = []; fake.resumable = ["tt1:1:3"]
        let resumed = await router.perform(.play(ref(.series, "tt1")))
        XCTAssertEqual(resumed, .playing(.rememberedSource))
        XCTAssertEqual(fake.log, ["resume tt1:1:3"])

        fake.resumable = []; fake.log = []
        let page = await router.perform(.play(ref(.series, "tt1")))
        XCTAssertEqual(page, .openedTitle(.needsSource))
        XCTAssertEqual(fake.log, ["resume tt1:1:3", "open series/tt1"])
    }

    func testPlayWithoutHistoryNeverPicksAFirstSource() async {
        let fake = FakeActions()
        let outcome = await ShortcutRouter(actions: fake).perform(.play(ref(.movie, "tt9")))
        XCTAssertEqual(outcome, .openedTitle(.noHistory))
        XCTAssertEqual(fake.log, ["open movie/tt9"])
    }

    func testPlayFallsBackToNewestHistoryRowAndMatchesType() async {
        let fake = FakeActions()
        fake.history = [row("tt5", "movie", at: 1), row("tt5", "series", s: 1, e: 1, at: 9)]
        fake.resumable = ["tt5"]
        let outcome = await ShortcutRouter(actions: fake).perform(.play(ref(.movie, "tt5")))
        XCTAssertEqual(outcome, .playing(.rememberedSource))
        XCTAssertEqual(fake.log, ["resume tt5"])
    }

    func testPlayNextUsesNewestSeriesRowInContinueWatching() async {
        let fake = FakeActions()
        // Continue Watching already turned finished episodes into Next Up rows.
        fake.continueList = [row("tt1", s: 1, e: 4, at: 5), row("tt2", s: 3, e: 1, at: 50), row("tt7", "movie", at: 99)]
        fake.resumable = ["tt2:3:1", "tt1:1:4"]
        let router = ShortcutRouter(actions: fake)
        let newest = await router.perform(.playNext(nil))
        XCTAssertEqual(newest, .playing(.rememberedSource))
        XCTAssertEqual(fake.log, ["resume tt2:3:1"])
        fake.log = []
        let chosen = await router.perform(.playNext(ref(.series, "tt1")))
        XCTAssertEqual(chosen, .playing(.rememberedSource))
        XCTAssertEqual(fake.log, ["resume tt1:1:4"])
    }

    func testPlayNextWithNothingInProgress() async {
        let fake = FakeActions()
        let router = ShortcutRouter(actions: fake)
        let none = await router.perform(.playNext(nil))
        XCTAssertEqual(none, .nothingToPlay)
        XCTAssertTrue(fake.log.isEmpty)
        let chosen = await router.perform(.playNext(ref(.series, "tt3")))
        XCTAssertEqual(chosen, .openedTitle(.noHistory))
        XCTAssertEqual(fake.log, ["open series/tt3"])
    }

    func testSearchOpenAndForYouRoute() async {
        let fake = FakeActions()
        let router = ShortcutRouter(actions: fake)
        let searched = await router.perform(.search("severance"))
        let opened = await router.perform(.open(ref(.movie, "tt1")))
        let forYou = await router.perform(.openForYou)
        XCTAssertEqual([searched, opened, forYou], [.searched, .openedTitle(.requested), .openedForYou])
        XCTAssertEqual(fake.log, ["search severance", "open movie/tt1", "forYou"])
    }

    func testCommandsBeforeTheGateWaitAndOnlyTheNewestRuns() async {
        let fake = FakeActions()
        fake.hasProfile = false
        let router = ShortcutRouter(actions: fake)
        let first = await router.perform(.search("old"))
        let second = await router.perform(.openForYou)
        XCTAssertEqual([first, second], [.queued, .queued])
        XCTAssertTrue(fake.log.isEmpty)
        let early = await router.deliverPending()
        XCTAssertNil(early)
        fake.hasProfile = true
        let delivered = await router.deliverPending()
        XCTAssertEqual(delivered, .openedForYou)
        XCTAssertEqual(fake.log, ["forYou"])
        let again = await router.deliverPending()
        XCTAssertNil(again, "a delivered command must not run twice")
    }

    func testProfileSwitchDropsQueuedCommand() async {
        let fake = FakeActions()
        fake.hasProfile = false
        let router = ShortcutRouter(actions: fake)
        await router.perform(.play(ref(.movie, "tt1")))
        router.discardPending()
        fake.hasProfile = true
        let delivered = await router.deliverPending()
        XCTAssertNil(delivered)
        XCTAssertTrue(fake.log.isEmpty)
    }
}

final class TitleCatalogTests: XCTestCase {
    func testEntitiesDedupeContinueBeforeLibraryAndSkipChannels() {
        let continueRows = [row("tt1", s: 2, e: 3, title: "Severance", at: 1), row("tt1", s: 2, e: 2, title: "Severance", at: 0),
                            row("ch1", "channel", title: "News", at: 5)]
        let library = [LibraryItem(id: "tt1", type: "series", name: "Severance"),
                       LibraryItem(id: "tt2", type: "movie", name: "Dune")]
        let all = TitleCatalog.entities(continueRows: continueRows, library: library)
        XCTAssertEqual(all.map(\.id), ["series/tt1", "movie/tt2"])
        XCTAssertEqual(all[0].subtitle, "Continue · S2 E3")
    }

    func testMatchIsFoldedAndRanksPrefixFirst() {
        let all = ["The Bear", "Bear Grylls", "Pokémon", "Dune"].enumerated().map {
            TitleEntity(id: "movie/tt\($0.offset)", name: $0.element, subtitle: "")
        }
        XCTAssertEqual(TitleCatalog.match("bear", in: all).map(\.name), ["Bear Grylls", "The Bear"])
        XCTAssertEqual(TitleCatalog.match("POKEMON", in: all).map(\.name), ["Pokémon"])
        XCTAssertEqual(TitleCatalog.match("  ", in: all).count, 4)
        XCTAssertTrue(TitleCatalog.match("zzz", in: all).isEmpty)
    }
}

private actor FakeSpotlight: SpotlightIndexing {
    var indexed: [[String]] = []
    var deleted: [[String]] = []
    var wipes = 0
    func index(_ records: [SpotlightRecord], domain: String) async throws { indexed.append(records.map(\.identifier)) }
    func delete(_ identifiers: [String]) async throws { deleted.append(identifiers) }
    func deleteAll() async throws { wipes += 1 }
}

final class SpotlightIndexTests: XCTestCase {
    private func records(_ library: [LibraryItem], _ cw: [WatchHistoryEntry] = []) -> [SpotlightRecord] {
        SpotlightCatalog.records(continueRows: cw, library: library)
    }

    func testRecordsCoverContinueAndLibraryOnce() {
        let out = records([LibraryItem(id: "tt1", type: "series", name: "Severance", releaseInfo: "2022", genres: ["Drama"]),
                           LibraryItem(id: "tt2", type: "movie", name: "Dune")],
                          [row("tt1", s: 1, e: 2, title: "Severance")])
        XCTAssertEqual(out.map(\.identifier), ["fastio.title.series/tt1", "fastio.title.movie/tt2"])
        XCTAssertEqual(out[0].detail, "Continue watching · Season 1, episode 2")
        XCTAssertEqual(out[1].detail, "Movie · Library")
    }

    func testRecordsAreCapped() {
        let many = (0..<(SpotlightCatalog.limit + 50)).map { LibraryItem(id: "tt\($0)", type: "movie", name: "M\($0)") }
        XCTAssertEqual(records(many).count, SpotlightCatalog.limit)
    }

    func testIncrementalApplyTouchesOnlyWhatChanged() async throws {
        let backend = FakeSpotlight()
        let state = FileManager.default.temporaryDirectory.appendingPathComponent("spot-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: state) }
        let store = SpotlightIndexStore(backend: backend, stateURL: state)
        // Fixed dates: records sort newest-saved first, so Date() would make order racy.
        let a = LibraryItem(id: "tt1", type: "movie", name: "A", savedAt: Date(timeIntervalSince1970: 2))
        let b = LibraryItem(id: "tt2", type: "movie", name: "B", savedAt: Date(timeIntervalSince1970: 1))

        await store.apply(records([a, b]), domain: "p1")
        let firstCalls = await store.callCount
        XCTAssertEqual(firstCalls, 1)
        let idle = await store.apply(records([a, b]), domain: "p1")
        XCTAssertTrue(idle.isEmpty)
        let idleCalls = await store.callCount
        XCTAssertEqual(idleCalls, 1, "an unchanged pass makes zero index calls")

        var renamed = b; renamed.name = "B2"
        let change = await store.apply(records([renamed]), domain: "p1")
        XCTAssertEqual(change.upserts.map(\.identifier), ["fastio.title.movie/tt2"])
        XCTAssertEqual(change.deletes, ["fastio.title.movie/tt1"])
        let indexed = await backend.indexed, deleted = await backend.deleted
        XCTAssertEqual(indexed, [["fastio.title.movie/tt1", "fastio.title.movie/tt2"], ["fastio.title.movie/tt2"]])
        XCTAssertEqual(deleted, [["fastio.title.movie/tt1"]])

        // State survives a relaunch: nothing is re-indexed.
        let reopened = SpotlightIndexStore(backend: backend, stateURL: state)
        let relaunch = await reopened.apply(records([renamed]), domain: "p1")
        XCTAssertTrue(relaunch.isEmpty)
    }

    func testProfileSwitchWipesBeforeIndexing() async {
        let backend = FakeSpotlight()
        let store = SpotlightIndexStore(backend: backend, stateURL: nil)
        let a = LibraryItem(id: "tt1", type: "movie", name: "A")
        await store.apply(records([a]), domain: "p1")
        let plan = await store.apply(records([a]), domain: "p2")
        let wipes = await backend.wipes
        XCTAssertEqual(wipes, 1)
        XCTAssertEqual(plan.upserts.count, 1, "the new profile's titles are indexed from scratch")
        await store.clear()
        let cleared = await backend.wipes
        XCTAssertEqual(cleared, 2)
        await store.clear()
        let again = await backend.wipes
        XCTAssertEqual(again, 2, "clearing an empty index is a no-op")
    }

    func testPlaybackProgressDoesNotChangeTheHistorySignature() {
        var playing = row("tt1", s: 1, e: 2)
        let before = SpotlightIndexer.historySignature([playing])
        playing.positionSeconds = 55
        playing.updatedAt = playing.updatedAt.addingTimeInterval(30)
        XCTAssertEqual(SpotlightIndexer.historySignature([playing]), before, "progress writes must not wake the indexer")
        playing.watched = true
        playing.positionSeconds = playing.durationSeconds
        XCTAssertNotEqual(SpotlightIndexer.historySignature([playing]), before, "finishing an episode changes Next Up")
        XCTAssertNotEqual(SpotlightIndexer.historySignature([playing, row("tt2", "movie")]), before)
    }

    func testDiffOf2000TitlesIsCheap() {
        let library = (0..<2000).map { LibraryItem(id: "tt\($0)", type: $0 % 2 == 0 ? "movie" : "series", name: "Title \($0)", genres: ["Drama"]) }
        let start = Date()
        let next = records(library)
        let previous = Dictionary(uniqueKeysWithValues: next.map { ($0.identifier, $0.fingerprint) })
        let plan = SpotlightCatalog.plan(previous: previous, next: next)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertTrue(plan.isEmpty)
        print("spotlight-diff-2000: \(Int(elapsed * 1000)) ms")
        XCTAssertLessThan(elapsed, 0.25)
    }
}

final class PlayNotificationTests: XCTestCase {
    func testPlayButtonPlaysAndBannerTapOpensPage() {
        let info = ShortcutCommand.play(ref(.series, "tt1", 2, 4)).userInfo
        XCTAssertEqual(PlayNotification.command(userInfo: info, action: PlayNotification.playAction),
                       .play(ref(.series, "tt1", 2, 4)))
        XCTAssertEqual(PlayNotification.command(userInfo: info, action: UNNotificationDefaultActionIdentifier),
                       .open(ref(.series, "tt1")))
        XCTAssertNil(PlayNotification.command(userInfo: info, action: UNNotificationDismissActionIdentifier))
        XCTAssertNil(PlayNotification.command(userInfo: [:], action: PlayNotification.playAction))
    }

    func testCategoryHasAForegroundPlayAction() {
        let category = PlayNotification.makeCategory()
        XCTAssertEqual(category.identifier, PlayNotification.category)
        XCTAssertEqual(category.actions.map(\.identifier), [PlayNotification.playAction])
        XCTAssertEqual(category.actions.first?.title, "Play")
        XCTAssertTrue(category.actions.first?.options.contains(.foreground) == true)
    }

    func testReadyIdentifiersAreStablePerEpisodeAndBodiesNameTheReason() {
        let r = ref(.series, "tmdb:1399", 8, 6)
        XCTAssertEqual(PlayNotification.identifier(r), PlayNotification.identifier(r))
        XCTAssertNotEqual(PlayNotification.identifier(r), PlayNotification.identifier(ref(.series, "tmdb:1399", 8, 5)))
        XCTAssertTrue(PlayNotification.identifier(r).hasPrefix(PlayNotification.readyPrefix))
        XCTAssertFalse(PlayNotification.identifier(r).hasPrefix(NotificationService.episodePrefix),
                       "ready alerts must survive the episode scheduler's cleanup")
        XCTAssertEqual(PlayNotification.body(r, episodeName: "The Bells", reason: .autopilot),
                       "Season 8, episode 6 · The Bells · Ready to play")
        XCTAssertEqual(PlayNotification.body(ref(.movie, "tt1"), episodeName: nil, reason: .newEpisode), "New episode")
    }
}
