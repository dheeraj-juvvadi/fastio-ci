import XCTest
@testable import Fastio

final class CloudV2BoardTests: XCTestCase {
    private typealias F = CloudV2Fixtures

    func testActiveJobsReserveDistinctLanesAndHistoryNeverOverlaps() throws {
        var live = F.item(1, status: "downloading", ready: false, age: 1200, cachedAgo: nil)
        live.activity.fraction = 0.51
        live.activity.eta = 300
        var stalled = F.item(2, status: "stalled (no seeds)", ready: false, age: 4000, cachedAgo: nil)
        stalled.activity.seeds = 0
        let history = F.item(3, age: 2500, cachedAgo: 1300)
        let overlap = F.item(4, age: 2100, cachedAgo: 800)
        var queued = F.item(1, status: "queued", ready: false, age: 90, cachedAgo: nil)
        queued.activity.inQueue = true
        let board = F.board([live, stalled, history, overlap], extras: .init(account: .available(.init(plan: 1)), queued: [queued]))
        let slots = board.slots
        XCTAssertEqual(slots.used, 2)
        XCTAssertEqual(slots.capacity, 3)
        XCTAssertEqual(slots.queue, [queued.id])
        XCTAssertEqual(slots.stalled, stalled.id)
        XCTAssertEqual(slots.slotByID[live.id], 1)
        XCTAssertEqual(board.all.ids.prefix(3).map { $0 }, [live.id, stalled.id, queued.id])
        XCTAssertNil(slots.slotByID[queued.id])
        XCTAssertNotEqual(slots.slotByID[live.id], slots.slotByID[stalled.id])
        XCTAssertNotEqual(slots.slotByID[overlap.id], slots.slotByID[history.id])
        XCTAssertEqual(slots.omittedRuns, 0)
        for lane in slots.lanes {
            for (newer, older) in zip(lane.runs, lane.runs.dropFirst()) {
                XCTAssertLessThanOrEqual(try XCTUnwrap(older.ended), newer.started)
            }
        }
        let run = try XCTUnwrap(slots.lanes.flatMap(\.runs).first { $0.id == live.id })
        XCTAssertEqual(run.projected, F.now.addingTimeInterval(300))
        XCTAssertNil(slots.lanes.flatMap(\.runs).first { $0.id == stalled.id }?.projected)
        XCTAssertEqual(board.issueIDs, [stalled.id])
        XCTAssertEqual(board.stored, 2)
        XCTAssertEqual(board.storedSize, 600)
        XCTAssertEqual(board.all.counts[.active], 3)
    }

    func testNoFakeRunsForPreexistingCacheMissingAndInvertedTimes() {
        let preCached = F.item(1, age: 250, cachedAgo: 400)
        let unknown = F.item(2, cachedAgo: nil)
        let future = F.item(3, age: 700, cachedAgo: -200)
        let old = F.item(4, age: 95_000, cachedAgo: 90_000)
        var idle = F.item(5, status: "downloading", ready: false)
        idle.activity.active = false
        let board = F.board([preCached, unknown, future, old, idle])
        XCTAssertTrue(board.slots.lanes.isEmpty)
        XCTAssertTrue(board.slots.slotByID.isEmpty)
        XCTAssertNil(board.slots.capacity)
        XCTAssertEqual(board.slots.used, 0)
        XCTAssertEqual(board.all.ids.count, 5)
        var enormous = CloudExtras()
        enormous.account = .available(.init(plan: 2, extraSlots: 10000))
        let bounded = F.board([], extras: enormous)
        XCTAssertEqual(bounded.slots.lanes.count, 24)
        XCTAssertEqual(bounded.slots.omittedLanes, 9986)
    }

    func testNarrowWindowClipsLeftEdgeHidesExpiredAndLimitsProjection() throws {
        let window = CloudWindow(now: F.now, range: .recent, compact: true)
        XCTAssertEqual(window.duration, 7200)
        XCTAssertEqual(CloudWindow(now: F.now, range: .recent, compact: false).duration, 10800)
        XCTAssertEqual(CloudWindow(now: F.now, range: .halfDay, compact: false).duration, 43200)
        XCTAssertEqual(CloudWindow(now: F.now, range: .day, compact: true).duration, 86400)
        XCTAssertEqual(window.ticks.first, window.start)
        XCTAssertEqual(window.ticks.last, window.end)
        let early = window.start.addingTimeInterval(-100)
        XCTAssertNil(window.span(.init(id: "expired", started: early, ended: window.start, projected: nil)))
        XCTAssertNil(window.span(.init(id: "later", started: window.end, ended: nil, projected: nil)))
        let live = try XCTUnwrap(window.span(.init(id: "live", started: early, ended: nil,
                                                    projected: window.end.addingTimeInterval(200))))
        XCTAssertEqual(live.start, 0)
        XCTAssertEqual(live.end, 1)
        XCTAssertEqual(live.forecast, 1 - window.fraction(F.now), accuracy: 0.0001)
        XCTAssertGreaterThan(live.forecast, 0)
        let history = try XCTUnwrap(window.span(.init(id: "finished", started: early,
                                                       ended: window.start.addingTimeInterval(5), projected: nil)))
        XCTAssertEqual(history.start, 0)
        XCTAssertEqual(history.end, 5.0 / 7200.0, accuracy: 0.000001)
        XCTAssertEqual(history.forecast, 0)
    }

    func testRowsAndFileSelectionStayLinkedAcrossFiltersAndRefresh() throws {
        let feature = F.item(1, files: [F.file(3), F.file(8, "Second.cut.mkv")])
        var show = F.item(2, "Weekend.S03.1080p", files: [F.file(17, "Weekend.S03E01.mkv")])
        show.activity.tags = ["Evening"]
        let live = F.item(3, status: "checkingResumeData", ready: false, cachedAgo: nil)
        let extra = F.item(4, "Receipts", kind: .file, files: [F.file(0, "Receipt.pdf")])
        let board = F.board([feature, show, live, extra, feature])
        XCTAssertEqual(board.all.counts[.all], 4)
        XCTAssertEqual(board.all.counts[.films], 1)
        XCTAssertEqual(board.all.counts[.shows], 1)
        XCTAssertEqual(board.all.counts[.active], 1)
        XCTAssertEqual(board.all.ids, [live.id, feature.id, show.id, extra.id])
        XCTAssertEqual(board.all.stepped(live.id, by: -1), live.id)
        XCTAssertEqual(board.all.stepped(live.id, by: 1), feature.id)
        XCTAssertEqual(board.all.stepped(extra.id, by: 1), extra.id)
        let search = CloudRows(jobs: board.jobs, query: .init(provider: .torbox, text: "SECOND.CUT"))
        XCTAssertEqual(search.ids, [feature.id])
        let tagged = CloudRows(jobs: board.jobs, query: .init(segment: .shows, text: " evening "))
        XCTAssertEqual(tagged.ids, [show.id])
        XCTAssertEqual(board.byID[show.id]?.title, "Weekend · S03 E01")
        XCTAssertEqual(CloudRows(jobs: board.jobs, query: .init(kind: .file)).ids, [extra.id])
        var selection = CloudSelection()
        selection.pick(try XCTUnwrap(board.byID[feature.id]))
        XCTAssertNil(selection.fileID, "Multi-video packs require an explicit file.")
        selection.fileID = "id:8"
        selection.reconcile(rows: search, jobs: board.byID)
        XCTAssertEqual(selection.fileID, "id:8")
        selection.panel = .send
        selection.reconcile(rows: tagged, jobs: board.byID)
        XCTAssertEqual(selection.id, show.id)
        XCTAssertEqual(selection.fileID, "id:17")
        XCTAssertEqual(selection.panel, .item)
        selection.reconcile(rows: CloudRows(), jobs: board.byID)
        XCTAssertNil(selection.id)
        XCTAssertNil(selection.fileID)
    }

    @MainActor func testOfflineWorkspaceUsesSingleSelectionAndNeverTouchesLiveTransport() {
        let settings = DebridSettings(torboxAPIKey: "fixture", cloudLibraryEnabled: true)
        let scope = CloudLibraryScope(profile: UUID(), settings: settings)
        let cached = F.item(1)
        let active = F.item(2, status: "downloading", ready: false)
        let client = CloudLibraryClient { _, _ in
            XCTFail("Preloaded view attempted a request.")
            throw CancellationError()
        }
        let model = CloudWorkspace(scope: scope, settings: settings, client: client, live: true, initial: F.board([cached, active]))
        model.setVisible(true)
        XCTAssertFalse(model.live)
        XCTAssertEqual(model.selection.id, active.id)
        model.panel(.doctor)
        model.pick(cached.id, reveal: true)
        XCTAssertEqual(model.selectedFile?.providerID, "0")
        XCTAssertEqual(model.reveal?.id, cached.id)
        XCTAssertEqual(model.selection.panel, .item)
        model.step(-1)
        XCTAssertEqual(model.selection.id, active.id)
        model.request(.delete, job: model.board.jobs[0])
        model.refresh()
        XCTAssertNil(model.confirmation)
        XCTAssertFalse(model.loading)
        model.setVisible(false)
        XCTAssertFalse(model.current)
        XCTAssertFalse(model.visible)
    }

    func testWatchedCleanupRequiresSevenDaysAndUnambiguousCompleteVideoSet() {
        let movie = F.item(1)
        let wrongYear = F.item(2, "Harbour.1997.1080p", files: [F.file(0, "Harbour.1997.mkv")])
        let anotherFile = F.item(3, files: [F.file(), F.file(2, "Other.mkv")])
        let unknownSidecar = F.item(4, files: [F.file(), F.file(2, "Keep.zip")])
        let withCaptions = F.item(5, files: [F.file(), F.file(2, "English.srt")])
        let premiumize = F.item(6, kind: .file)
        let saved = LibraryItem(id: "tt1000001", type: "movie", name: "Harbour",
                               poster: "https://art.invalid/h.jpg", banner: "https://art.invalid/b.jpg", releaseInfo: "2023")
        let watch = WatchHistoryEntry(id: saved.id, itemID: saved.id, mediaType: "movie", title: "Harbour",
                                      updatedAt: F.now.addingTimeInterval(-CloudTidy.gracePeriod), watched: true)
        var items = [movie, wrongYear, anotherFile, unknownSidecar, withCaptions, premiumize]
        for i in items.indices { items[i].activity.created = F.now.addingTimeInterval(-31 * 86400) }
        var profile = CloudProfileMedia(saved: [saved], history: [watch])
        let board = F.board(items, profile: profile)
        XCTAssertEqual(Set(board.tidy.watchedIDs), Set([movie.id, withCaptions.id]))
        XCTAssertEqual(board.tidy.eligibleBytes, 600)
        XCTAssertEqual(board.byID[movie.id]?.media.poster?.host, "art.invalid")
        XCTAssertNil(board.byID[wrongYear.id]?.media.poster)
        XCTAssertTrue(F.board([movie], profile: profile).tidy.watchedIDs.isEmpty,
                      "A newer replacement must not inherit a previous copy's watched mark.")
        profile.history[0].updatedAt.addTimeInterval(1)
        XCTAssertTrue(F.board(items, profile: profile).tidy.watchedIDs.isEmpty)
        profile.history = [watch]
        profile.saved.append(.init(id: "tt1000002", type: "movie", name: "Harbour", releaseInfo: "2023"))
        XCTAssertTrue(F.board(items, profile: profile).tidy.watchedIDs.isEmpty)
        XCTAssertTrue(F.board(items).tidy.watchedIDs.isEmpty)
    }

    func testSeriesTaggingAndWatchedPacksRejectCombinedPartialAndDuplicateEpisodes() {
        let first = F.file(1, "The.River.S02E01.mkv")
        let second = F.file(2, "The.River.S02E02.mkv")
        let full = F.item(1, "The.River.S02.1080p", files: [first, second])
        let combined = F.item(2, "The.River.S02", files: [F.file(3, "The.River.S02E01E02.mkv")])
        let duplicates = F.item(3, "The.River.S02", files: [first, F.file(4, first.name)])
        var tagged = F.item(4, "The.River.S03", files: [F.file(5, "The.River.S03E01.mp4")])
        tagged.activity.tags = ["THE RIVER"]
        var missingTags = F.item(5, "The.River.S04", files: [F.file(6, "The.River.S04E01.mp4")])
        missingTags.activity.tags = nil
        let marks = [1, 2].map { (ep: Int) in
            WatchedItem(id: "river:\(ep)", itemID: "tt4444444", type: "series", name: "The River",
                        season: 2, episode: ep, markedAt: F.now.addingTimeInterval(-30 * 86400))
        }
        var items = [full, combined, duplicates, tagged, missingTags]
        for i in items.indices { items[i].activity.created = F.now.addingTimeInterval(-31 * 86400) }
        let partial = F.board(items, profile: .init(watched: [marks[0]]))
        XCTAssertTrue(partial.tidy.watchedIDs.isEmpty)
        let board = F.board(items, profile: .init(watched: marks))
        XCTAssertEqual(board.tidy.watchedIDs, [full.id])
        XCTAssertEqual(board.tidy.groups.map(\.name), ["The River"])
        XCTAssertEqual(Set(board.tidy.groups.first?.ids ?? []), Set([full.id, combined.id, duplicates.id]))
        XCTAssertEqual(CloudTidy.tagName(" The: River? "), "The River")
        XCTAssertNil(CloudTidy.tagName("/*?*"))
        XCTAssertNil(CloudTidy.tagName(String(repeating: "a", count: 200)))
    }

    func testUnknownSizesAndOverflowStayUnknown() {
        var item = F.item(1, files: [F.file(1, "A.mov", size: Int64.max), F.file(2, "B.mov", size: 1)])
        item.activity.bytes = nil
        XCTAssertNil(item.knownSize)
        let board = F.board([item])
        XCTAssertNil(board.storedSize)
        XCTAssertNil(board.all.sections.first?.size)
        XCTAssertNil(CloudActivity.progress(.infinity))
        XCTAssertNil(CloudActivity.progress(-0.25))
        XCTAssertNil(CloudActivity.date("today"))
        XCTAssertEqual(CloudActivity.progress(1), 1)
        XCTAssertEqual(CloudActivity.progress(100), 1)
    }
}
