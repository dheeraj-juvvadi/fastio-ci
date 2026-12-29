import Combine
import CoreGraphics
import CryptoKit
import Foundation
import XCTest
import os
@testable import Fastio

/// Intentionally ignores cancellation until opened, like an uncooperative
/// addon or a file write already in progress. No delay determines the winner.
private actor FirstPaintGate {
    private var opened = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var arrivals = 0

    func wait() async {
        arrivals += 1
        guard !opened else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        opened = true
        for waiter in waiting { waiter.resume() }
        waiting.removeAll()
    }
}

private actor FirstPaintCatalogs: HomeCatalogClient {
    enum Response: Sendable {
        case page([MediaItem])
        case held([MediaItem], FirstPaintGate)
        case failed
    }

    private var replies: [String: [Response]]
    private(set) var requests: [String] = []

    init(_ replies: [String: [Response]]) { self.replies = replies }

    func catalog(type: String, id: String, skip: Int?, limit: Int?) async throws -> CatalogResponse {
        let path = id + (skip.map { "/skip=\($0)" } ?? "")
        requests.append(path)
        guard type == "movie", limit == nil, var queue = replies[path], !queue.isEmpty else {
            XCTFail("Unexpected catalog request for \(path)")
            throw AddonError.invalidURL("fixture")
        }
        let reply = queue.removeFirst()
        replies[path] = queue
        switch reply {
        case .page(let items): return CatalogResponse(metas: items)
        case .held(let items, let gate):
            await gate.wait()
            return CatalogResponse(metas: items)
        case .failed: throw AddonError.offline(url: URL(fileURLWithPath: "/offline"))
        }
    }
}

/// Session-local and fail-closed. No shared HTTP/cache overrides or live hosts.
private final class FirstPaintProtocol: URLProtocol, @unchecked Sendable {
    private struct Reply: Sendable {
        var data: Data
        var count = 0
    }

    static let gif = Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==")!
    private static let replies = OSAllocatedUnfairLock(initialState: [URL: Reply]())

    static func plan(_ url: URL, data: Data = gif) {
        replies.withLock { state in
            state[url] = Reply(data: data, count: state[url]?.count ?? 0)
        }
    }

    static func count(_ url: URL) -> Int { replies.withLock { $0[url]?.count ?? 0 } }
    static func forget(_ url: URL) { replies.withLock { $0[url] = nil } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200,
                                                                   httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let body = Self.replies.withLock { state -> Data? in
            state[url]?.count += 1
            return state[url]?.data
        }
        guard let body else {
            XCTFail("Unplanned image request")
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class HomeFirstPaintSpeedTests: XCTestCase {
    private struct Deadline: Error {}

    private func eventually(_ message: String, file: StaticString = #filePath, line: UInt = #line,
                            _ ready: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await ready()) {
            guard ContinuousClock.now < deadline else {
                XCTFail(message, file: file, line: line)
                throw Deadline()
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func item(_ id: String) -> MediaItem {
        MediaItem(id: id, type: .movie, name: id, background: "https://paint.invalid/\(id).png")
    }

    private func section(_ id: String, host: String = "fixture", extras: [CatalogExtra]? = nil) -> HomeCatalogSection {
        let addon = InstalledAddon(name: "Fixture", manifestURL: "https://\(host).invalid/manifest.json")
        return HomeCatalogSection(id: id, title: id, addon: addon,
                                  catalog: AddonCatalog(type: "movie", id: id, extra: extras))
    }

    private func request(_ section: HomeCatalogSection, _ pages: HomeCatalogPages,
                         retry: Int = 0) -> HomeCatalogShelfRequest {
        HomeCatalogShelfRequest(visible: true, section: section, profile: pages.profile, isTop10: false,
                                hideUnreleased: false, retryID: retry, pages: pages)
    }

    func testFirstEligibleBatchPaintsWhileStragglerIsHeldAndLatestSelectionStaysPut() async throws {
        let slow = FirstPaintGate(), fast = FirstPaintGate()
        let noArt = MediaItem(id: "blank", type: .movie, name: "Blank", poster: " ", background: "relative")
        let future = MediaItem(id: "later", type: .movie, name: "Later", year: 9999, poster: "file:///later.png")
        let duplicate = MediaItem(id: "b2", type: .movie, name: "Other version", poster: "file:///other.png")
        let client = FirstPaintCatalogs([
            "slow": [.held([item("a1"), item("a2"), duplicate, item("a4")], slow)],
            "ineligible": [.page([noArt, future])],
            "fast": [.held([noArt, item("b1"), item("b2"), item("b3")], fast)]
        ])
        let loader = HomeHeroLoader { _ in client }
        let sources = [section("slow"), section("ineligible"), section("fast")]
        let updates = OSAllocatedUnfairLock(initialState: [[String]]())
        let observer = loader.$entries.compactMap { $0 }.sink { entries in
            updates.withLock { $0.append(entries.map(\.item.id)) }
        }
        let load = Task {
            await loader.load(sections: sources, key: "home", preferences: HomePreferences(hideUnreleased: true))
        }
        defer {
            observer.cancel()
            load.cancel()
            Task { await slow.open(); await fast.open() }
        }
        try await eventually("All three primary catalogs should start concurrently") {
            let calls = await client.requests
            let pending = await slow.arrivals
            return calls.count == 3 && pending == 1
        }
        XCTAssertNil(loader.entries)
        await fast.open()
        try await eventually("A usable batch must publish before the slow catalog completes") {
            loader.entries?.map(\.item.id) == ["b1", "b2", "b3"]
        }
        XCTAssertNil(loader.finishedKey)
        XCTAssertEqual(loader.entries?.compactMap(\.rank), [2, 3, 4])
        XCTAssertEqual(loader.selection.id, "movie/b1")
        loader.selection.id = "movie/b2" // A turn made while waiting for the first provider.
        await slow.open()
        await load.value

        XCTAssertEqual(loader.finishedKey, "home")
        XCTAssertEqual(loader.entries?.map(\.item.id), ["a1", "a2", "b1", "b2", "a4", "b3"])
        XCTAssertEqual(loader.entries?.compactMap(\.rank), [1, 2, 2, 3, 4, 4])
        XCTAssertEqual(loader.entries?.first(where: { $0.item.id == "b2" })?.catalogName, "slow")
        XCTAssertEqual(loader.selection.id, "movie/b2")
        for desktop in [false, true] {
            let painted = try XCTUnwrap(loader.visibleEntries(desktop: desktop))
            XCTAssertEqual(painted.map(\.item.id), ["a1", "b2", "a2", "b1", "a4", "b3"])
            XCTAssertEqual(painted.first(where: { $0.item.id == "b2" })?.item, item("b2"))
        }
        XCTAssertEqual(updates.withLock { $0.count }, 2)
    }

    func testSelectionBeyondInterleavedCapSurvivesBothLayoutLimits() async throws {
        let gate = FirstPaintGate()
        let a = (1...10).map { item("a\($0)") }, b = (1...10).map { item("b\($0)") }
        let client = FirstPaintCatalogs(["a": [.held(a, gate)], "b": [.page(b)]])
        let loader = HomeHeroLoader { _ in client }
        let sources = [section("a"), section("b")]
        let load = Task { await loader.load(sections: sources, key: "limits", preferences: HomePreferences()) }
        defer { load.cancel(); Task { await gate.open() } }
        try await eventually("First batch should fill all eight desktop slots") { loader.entries?.count == 8 }
        loader.selection.id = "movie/b6"
        await gate.open()
        await load.value
        let full = try XCTUnwrap(loader.visibleEntries(desktop: true))
        let compact = try XCTUnwrap(loader.visibleEntries(desktop: false))
        XCTAssertEqual(loader.entries?.map(\.item.id), ["a1", "b1", "a2", "b2", "a3", "b3", "a4", "b4"])
        XCTAssertEqual(full.count, 8)
        XCTAssertEqual(Set(full.map(\.id)).count, 8)
        XCTAssertEqual(compact.count, 6)
        XCTAssertEqual(loader.selection.index(in: full.map(\.id)), 5)
        XCTAssertEqual(loader.selection.index(in: compact.map(\.id)), 5)
        XCTAssertEqual(full.first(where: { $0.id == "movie/b6" })?.rank, 6)
        loader.selection.id = full.last?.id
        XCTAssertEqual(loader.visibleEntries(desktop: false)?.last?.id, full.last?.id)
    }

    func testCancelledPartialCanRestartSameKeyAndLateCompletionCannotReplaceIt() async throws {
        let oldGate = FirstPaintGate(), newGate = FirstPaintGate()
        let client = FirstPaintCatalogs([
            "slow": [.held([item("old")], oldGate), .held([item("new")], newGate)],
            "fast": [.page([item("kept")]), .page([item("kept")])]
        ])
        let loader = HomeHeroLoader { _ in client }
        let sources = [section("slow"), section("fast")]
        let old = Task { await loader.load(sections: sources, key: "same", preferences: HomePreferences()) }
        defer { old.cancel(); Task { await oldGate.open(); await newGate.open() } }
        try await eventually("The first result should be visible before cancellation") {
            let waiting = await oldGate.arrivals
            return waiting == 1 && loader.entries?.first?.item.id == "kept"
        }
        old.cancel()
        let replacement = Task { await loader.load(sections: sources, key: "same", preferences: HomePreferences()) }
        defer { replacement.cancel() }
        try await eventually("The partial result must not suppress a new load") { await newGate.arrivals == 1 }
        XCTAssertEqual(loader.entries?.first?.item.id, "kept")
        XCTAssertNil(loader.finishedKey)
        await newGate.open()
        await replacement.value
        await oldGate.open()
        await old.value
        await loader.load(sections: sources, key: "same", preferences: HomePreferences())
        XCTAssertEqual(loader.entries?.map(\.item.id), ["new", "kept"])
        XCTAssertEqual(loader.visibleEntries(desktop: true)?.first?.item.id, "kept")
        XCTAssertEqual(loader.finishedKey, "same")
        let requests = await client.requests
        XCTAssertEqual(requests.count, 4)
    }

    func testReplacedSourceCannotPublishEvenAnEarlyFrameIntoAnotherProfile() async throws {
        let oldGate = FirstPaintGate(), newGate = FirstPaintGate()
        let client = FirstPaintCatalogs(["old": [.held([item("old")], oldGate)],
                                         "new": [.held([item("new")], newGate)]])
        let loader = HomeHeroLoader { _ in client }
        let oldSource = section("old"), newSource = section("new")
        let old = Task { await loader.load(sections: [oldSource], key: "old", preferences: HomePreferences()) }
        defer { old.cancel(); Task { await oldGate.open(); await newGate.open() } }
        try await eventually("Old provider should be pending") { await oldGate.arrivals == 1 }
        let current = Task { await loader.load(sections: [newSource], key: "new", preferences: HomePreferences()) }
        defer { current.cancel() }
        try await eventually("New profile should own the loader") { await newGate.arrivals == 1 }
        await oldGate.open()
        await old.value
        XCTAssertEqual(loader.activeKey, "new")
        XCTAssertNil(loader.entries)
        XCTAssertNil(loader.finishedKey)
        XCTAssertNil(loader.selection.id)
        await newGate.open()
        await current.value
        XCTAssertEqual(loader.entries?.map(\.item.id), ["new"])
        XCTAssertEqual(loader.finishedKey, "new")
    }

    func testSameKeyRetryCannotPinAFilteredTitleFromACancelledBatch() async throws {
        let gate = FirstPaintGate()
        let future = MediaItem(id: "old", type: .movie, name: "Old", year: 9999, background: "file:///old.png")
        let fresh = (1...8).map { item("new-\($0)") }
        let client = FirstPaintCatalogs(["fast": [.page([item("old")]), .page(fresh + [future])],
                                         "slow": [.held([], gate), .page([])]])
        let loader = HomeHeroLoader { _ in client }
        let sources = [section("fast"), section("slow")]
        let home = HomePreferences(hideUnreleased: true)
        let old = Task { await loader.load(sections: sources, key: "retry", preferences: home) }
        defer { old.cancel(); Task { await gate.open() } }
        try await eventually("The old title should be selected during the first load") {
            let waiting = await gate.arrivals
            return waiting == 1 && loader.selection.id == "movie/old"
        }
        old.cancel()
        await gate.open()
        await old.value
        XCTAssertNil(loader.finishedKey)
        await loader.load(sections: sources, key: "retry", preferences: home)
        XCTAssertEqual(loader.visibleEntries(desktop: true)?.map(\.item), fresh)
        XCTAssertEqual(loader.selection.id, "movie/new-1")
    }

    func testFallbackOnlyTriesDistinctSourcesInOrderAndStopsAtTheBudget() async {
        let primary = section("primary"), a = section("a"), b = section("b"), c = section("c")
        let fallback = [primary, a, a, b, c, section("d")]
        for success in [true, false] {
            let client = FirstPaintCatalogs(["primary": [.failed], "a": [.page([])],
                                             "b": [.page(success ? [item("hit")] : [])], "c": [.page([])]])
            let loader = HomeHeroLoader { _ in client }
            await loader.load(sections: [primary], fallback: fallback, key: "fallback", preferences: HomePreferences())
            let requests = await client.requests
            XCTAssertEqual(requests, success ? ["primary", "a", "b"] : ["primary", "a", "b", "c"])
            XCTAssertEqual(loader.entries?.map(\.item.id), success ? ["hit"] : [])
            XCTAssertEqual(loader.finishedKey, "fallback")
        }
    }

    func testHeroAndShelfJoinOnePageAndLateShelfStillGetsEveryShuffleTitle() async throws {
        let pages = HomeCatalogPages(profile: UUID()), gate = FirstPaintGate()
        let source = section("popular", extras: [CatalogExtra(name: "genre", isRequired: true, options: ["Drama"])])
        let all = (1...48).map { item("movie-\($0)") }
        let client = FirstPaintCatalogs(["popular?genre=Drama": [.held(all, gate)]])
        let hero = HomeHeroLoader { _ in client }
        let shelf = HomeCatalogLoader { _ in client }
        let row = request(source, pages)
        let first = Task { await hero.load(sections: [source], key: "shared", pages: pages, preferences: HomePreferences()) }
        let second = Task { await shelf.load(source, shelf: row) }
        defer {
            first.cancel()
            second.cancel()
            Task { await gate.open() }
        }
        try await eventually("The two consumers should share the same page-one operation") {
            let callers = await pages.waiterCount(for: source)
            let arrivals = await gate.arrivals
            return callers == 2 && arrivals == 1
        }
        await gate.open()
        await first.value
        await second.value
        XCTAssertEqual(hero.entries?.map(\.item), Array(all.prefix(8)))
        XCTAssertEqual(shelf.items, all)
        let late = HomeCatalogLoader { _ in client }
        await late.load(source, shelf: row)
        XCTAssertEqual(late.items, all)
        let requests = await client.requests
        XCTAssertEqual(requests, ["popular?genre=Drama"])
    }

    func testSharedPageKeepsOriginalRanksAndRawPaginationCursor() async {
        let pages = HomeCatalogPages(profile: UUID())
        let source = section("top", extras: [CatalogExtra(name: "skip")])
        let first = [item("1"), item("1"), item("2")]
        let tail = (3...24).map { item(String($0)) }
        let client = FirstPaintCatalogs(["top": [.page(first)], "top/skip=3": [.page(tail)]])
        let hero = HomeHeroLoader { _ in client }
        let shelf = HomeCatalogLoader { _ in client }
        await hero.load(sections: [source], key: "pagination", pages: pages, preferences: HomePreferences())
        await shelf.load(source, shelf: request(source, pages))
        XCTAssertEqual(hero.entries?.compactMap(\.rank), [1, 3])
        XCTAssertEqual(shelf.items, (1...18).map { item(String($0)) })
        let requests = await client.requests
        XCTAssertEqual(requests, ["top", "top/skip=3"])
    }

    func testEitherPageConsumerCanLeaveWhileTheOtherKeepsWaiting() async throws {
        for cancelHero in [true, false] {
            let gate = FirstPaintGate(), pages = HomeCatalogPages(profile: UUID())
            let source = section("shared"), row = request(source, pages)
            let client = FirstPaintCatalogs(["shared": [.held([item("shared")], gate)]])
            let hero = HomeHeroLoader { _ in client }
            let shelf = HomeCatalogLoader { _ in client }
            let a = Task { await hero.load(sections: [source], key: "hero", pages: pages, preferences: HomePreferences()) }
            let b = Task { await shelf.load(source, shelf: row) }
            defer { a.cancel(); b.cancel(); Task { await gate.open() } }
            try await eventually("Both page waiters must register") { await pages.waiterCount(for: source) == 2 }
            let leaving = cancelHero ? a : b
            leaving.cancel()
            try await eventually("Cancellation should release only one waiter") {
                await pages.waiterCount(for: source) == 1
            }
            await leaving.value
            await gate.open()
            await a.value
            await b.value
            XCTAssertEqual(hero.entries?.first?.item.id, cancelHero ? nil : "shared")
            XCTAssertEqual(shelf.items?.first?.id, cancelHero ? "shared" : nil)
            XCTAssertNil(shelf.failure)
            let requests = await client.requests
            XCTAssertEqual(requests, ["shared"])
        }
    }

    func testFailuresRetriesAndTransportOrProfileChangesCannotReuseTheWrongPage() async throws {
        let pages = HomeCatalogPages(profile: UUID())
        let first = section("top"), changed = section("top", host: "other")
        let client = FirstPaintCatalogs(["top": [
            .failed, .page([item("initial")]), .page([item("forced")]), .page([item("button")]),
            .page([item("transport")]), .page([item("profile")]), .page([item("next-visit")])
        ]])
        let loader = HomeCatalogLoader { _ in client }
        let row = request(first, pages)
        await loader.load(first, shelf: row)
        XCTAssertEqual(loader.failure, .offline)
        let newReader = HomeCatalogLoader { _ in client }
        await newReader.load(first, shelf: row)
        XCTAssertEqual(newReader.items?.first?.id, "initial")
        await newReader.retry(first, shelf: row)
        XCTAssertEqual(newReader.items?.first?.id, "forced")
        await newReader.load(first, shelf: request(first, pages, retry: 1))
        XCTAssertEqual(newReader.items?.first?.id, "button")
        await newReader.load(changed, shelf: request(changed, pages))
        XCTAssertEqual(newReader.items?.first?.id, "transport")
        let switched = HomeCatalogShelfRequest(visible: true, section: first, profile: UUID(), isTop10: false,
                                               hideUnreleased: false, pages: pages)
        XCTAssertNil(switched.pages)
        await newReader.load(first, shelf: switched)
        XCTAssertEqual(newReader.items?.first?.id, "profile")
        let visit = HomeCatalogPages(profile: pages.profile)
        await newReader.load(first, shelf: request(first, visit))
        XCTAssertEqual(newReader.items?.first?.id, "next-visit")
        let requests = await client.requests
        XCTAssertEqual(requests.count, 7)
    }

    func testPlanDistinguishesNoSourcesFromHydrationAndReusesUnrelatedRevisions() throws {
        let profile = UUID()
        let catalog = AddonCatalog(type: "movie", id: "top")
        let addon = InstalledAddon(name: "Fixture", manifestURL: "https://fixture.invalid/manifest.json",
                                   manifest: AddonManifest(id: "fixture", name: "Fixture", catalogs: [catalog]))
        let empty = HomeSectionPlan(.init(profile: profile, addons: [], home: HomePreferences(), collections: []))
        XCTAssertNil(empty.heroKey)
        XCTAssertTrue(empty.layout.ids.isEmpty)
        var home = HomePreferences()
        let input = HomeSectionPlan.Revision(profile: profile, addons: [addon], home: home, collections: [])
        let first = HomeSectionPlan(input, reusing: empty)
        let key = try XCTUnwrap(first.heroKey)
        let source = try XCTUnwrap(first.hero.first)
        home.heroStyle = .gallery
        home.seriesMetadata = ["unrelated": item("unrelated")]
        XCTAssertEqual(input, .init(profile: profile, addons: [addon], home: home, collections: []))
        let pin = UserCollection(id: "weekend", title: "Weekend", pinToTop: true)
        let pinned = HomeSectionPlan(.init(profile: profile, addons: [addon], home: home, collections: [pin]),
                                     reusing: first)
        XCTAssertTrue(first.pages === pinned.pages)
        XCTAssertEqual(pinned.heroKey, key)
        XCTAssertEqual(pinned.layout.ids, [source.id, "collection/weekend"])
        home.hideUnreleased = true
        let filtered = HomeSectionPlan(.init(profile: profile, addons: [addon], home: home, collections: [pin]),
                                       reusing: pinned)
        XCTAssertNotEqual(filtered.heroKey, key)
        XCTAssertTrue(filtered.pages === pinned.pages)
        let switched = HomeSectionPlan(.init(profile: UUID(), addons: [addon], home: home, collections: [pin]),
                                       reusing: filtered)
        XCTAssertFalse(switched.pages === filtered.pages)
        XCTAssertNotEqual(switched.heroKey, filtered.heroKey)
        home.shelves = [HomeShelfPreference(id: source.id, enabled: false)]
        let disabled = HomeSectionPlan(.init(profile: profile, addons: [addon], home: home, collections: []))
        XCTAssertNil(disabled.heroKey)
    }

    // MARK: - Public image write-behind

    private struct Images {
        let folder: URL
        let url: URL
        let session: URLSession
        let gate: FirstPaintGate
        let pipeline: ImagePipeline

        var destination: URL {
            let hash = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
            return folder.appendingPathComponent(hash)
        }

        var size: CGSize { CGSize(width: 64, height: 96) }
    }

    private func imageSession(privateHeaders: Bool = false) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.protocolClasses = [FirstPaintProtocol.self]
        if privateHeaders { config.httpAdditionalHeaders = ["X-Paint-Fixture": "private"] }
        return URLSession(configuration: config)
    }

    private func withImages(_ body: @MainActor (Images) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("paint-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = try XCTUnwrap(URL(string: "https://paint.invalid/\(UUID()).gif"))
        let session = imageSession(), gate = FirstPaintGate()
        let pipeline = ImagePipeline(directory: folder, session: session, beforeDiskCommit: { await gate.wait() })
        FirstPaintProtocol.plan(url)
        defer {
            session.invalidateAndCancel()
            FirstPaintProtocol.forget(url)
            try? FileManager.default.removeItem(at: folder)
        }
        do {
            try await body(Images(folder: folder, url: url, session: session, gate: gate, pipeline: pipeline))
            await gate.open()
            try await eventually("All staged writes should retire") { await pipeline.pendingDiskWrites == 0 }
        } catch {
            await gate.open()
            await pipeline.clearDiskCache()
            throw error
        }
    }

    /// The timeout only detects a regression where returning the image still
    /// waits for persistence. The writer is held until the test opens the gate.
    private func readWhileHeld(_ fixture: Images, url: URL? = nil) async throws -> CGImageBox {
        let complete = OSAllocatedUnfairLock(initialState: false)
        let task = Task {
            let box = await fixture.pipeline.imageBox(for: url ?? fixture.url, targetSize: fixture.size, scale: 1)
            complete.withLock { $0 = true }
            return box
        }
        defer { task.cancel() }
        try await eventually("The decoder must return pixels while the atomic commit is held") {
            let started = await fixture.gate.arrivals
            return started > 0 && complete.withLock { $0 }
        }
        let result = await task.value
        return try XCTUnwrap(result)
    }

    func testVisibleDecodePrecedesCommitAndPendingBytesOnlyServePublicReaders() async throws {
        try await withImages { fixture in
            let first = try await readWhileHeld(fixture)
            XCTAssertEqual(first.image.width, 1)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destination.path))
            let warm = await fixture.pipeline.imageBox(for: fixture.url, targetSize: fixture.size, scale: 1)
            XCTAssertTrue(warm === first)
            let disk = await fixture.pipeline.diskArtwork(for: fixture.url, targetSize: fixture.size, scale: 1)
            XCTAssertNil(disk)
            let offline = ImagePipeline(directory: fixture.folder, session: fixture.session, offlineOnly: true)
            let missing = await offline.imageBox(for: fixture.url, targetSize: fixture.size, scale: 1)
            XCTAssertNil(missing)

            await fixture.pipeline.purgeDecoded()
            let other = ImagePipeline(directory: fixture.folder, session: fixture.session)
            let reused = await other.imageBox(for: fixture.url, targetSize: fixture.size, scale: 2)
            XCTAssertNotNil(reused)
            XCTAssertEqual(FirstPaintProtocol.count(fixture.url), 1)
            let privateSession = imageSession(privateHeaders: true)
            defer { privateSession.invalidateAndCancel() }
            FirstPaintProtocol.plan(fixture.url, data: Data("invalid".utf8))
            let privatePipeline = ImagePipeline(directory: fixture.folder, session: privateSession)
            let denied = await privatePipeline.imageBox(for: fixture.url, targetSize: fixture.size, scale: 1)
            XCTAssertNil(denied)
            XCTAssertEqual(FirstPaintProtocol.count(fixture.url), 2)
            let pending = await fixture.pipeline.pendingDiskWrites
            XCTAssertEqual(pending, 1)
            await fixture.gate.open()
            try await eventually("A successful write must finish and expose the exact encoded file") {
                await fixture.pipeline.pendingDiskWrites == 0
            }
            XCTAssertEqual(try Data(contentsOf: fixture.destination), FirstPaintProtocol.gif)
            let restored = await offline.imageBox(for: fixture.url, targetSize: fixture.size, scale: 1)
            XCTAssertNotNil(restored)
            XCTAssertEqual(FirstPaintProtocol.count(fixture.url), 2)
        }
    }

    func testClearAndProfileSwitchDiscardStagedAndQueuedWritesIncludingTemporaryFiles() async throws {
        for clear in [true, false] {
            try await withImages { fixture in
                let other = fixture.url.deletingLastPathComponent().appendingPathComponent("\(UUID()).gif")
                FirstPaintProtocol.plan(other)
                defer { FirstPaintProtocol.forget(other) }
                _ = try await readWhileHeld(fixture)
                _ = try await readWhileHeld(fixture, url: other)
                let pending = await fixture.pipeline.pendingDiskWrites
                XCTAssertEqual(pending, 2)
                let started = await fixture.gate.arrivals
                XCTAssertEqual(started, 1, "The second image should still be queued")
                if clear { await fixture.pipeline.clearDiskCache() }
                else { await fixture.pipeline.profileChanged() }
                let usage = await fixture.pipeline.decodedUsage
                XCTAssertEqual(usage.count, 0)
                await fixture.gate.open()
                try await eventually("A stale writer must retire without replacing its destination") {
                    await fixture.pipeline.pendingDiskWrites == 0
                }
                let arrivals = await fixture.gate.arrivals
                XCTAssertEqual(arrivals, 1)
                XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path).isEmpty)
                let disk = await fixture.pipeline.diskArtwork(for: fixture.url, targetSize: fixture.size, scale: 1)
                XCTAssertNil(disk)
            }
        }
    }

    func testReplacementForSameURLSurvivesPreviousGenerationFinishingLate() async throws {
        try await withImages { fixture in
            _ = try await readWhileHeld(fixture)
            await fixture.pipeline.profileChanged()
            var replacement = FirstPaintProtocol.gif
            replacement[13] = 0xff // A different palette, still a complete GIF.
            FirstPaintProtocol.plan(fixture.url, data: replacement)
            _ = try await readWhileHeld(fixture)
            XCTAssertEqual(FirstPaintProtocol.count(fixture.url), 2)
            await fixture.gate.open()
            try await eventually("Only the new generation should reach the final path") {
                await fixture.pipeline.pendingDiskWrites == 0
            }
            XCTAssertEqual(try Data(contentsOf: fixture.destination), replacement)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path).count, 1)
        }
    }

    func testWriterBacklogIsBoundedAndRejectedBytesNeverReachIt() async throws {
        try await withImages { fixture in
            FirstPaintProtocol.plan(fixture.url, data: Data("<html>error</html>".utf8))
            let invalid = await fixture.pipeline.imageBox(for: fixture.url, targetSize: fixture.size, scale: 1)
            XCTAssertNil(invalid)
            let rejected = await fixture.pipeline.pendingDiskWrites
            XCTAssertEqual(rejected, 0)
            let urls = (0..<30).map { fixture.url.appendingPathComponent("\($0).gif") }
            for url in urls { FirstPaintProtocol.plan(url) }
            defer { for url in urls { FirstPaintProtocol.forget(url) } }
            let complete = OSAllocatedUnfairLock(initialState: false)
            let warm = Task {
                await fixture.pipeline.prefetch(urls: urls, targetSize: fixture.size, scale: 1)
                complete.withLock { $0 = true }
            }
            defer { warm.cancel() }
            try await eventually("A full writer queue must not hold up the prefetch callers") {
                let started = await fixture.gate.arrivals
                return started == 1 && complete.withLock { $0 }
            }
            await warm.value
            let queued = await fixture.pipeline.pendingDiskWrites
            XCTAssertEqual(queued, 24)
            XCTAssertTrue(urls.allSatisfy { FirstPaintProtocol.count($0) == 1 })
            await fixture.gate.open()
            try await eventually("The single writer should drain the admitted jobs") {
                await fixture.pipeline.pendingDiskWrites == 0
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path).count, 24)
        }
    }

    func testNearbyArtworkCannotEvictTheVisiblePosterOrBackdrop() throws {
        let box = try XCTUnwrap(ImagePipeline.decodeArtwork(data: FirstPaintProtocol.gif, maxPixel: 32))
        let large = CGImageBox(box.image, animation: nil, encodedBytes: box.cost)
        var cache = DecodedArtworkCache(posterLimit: box.cost, backdropLimit: large.cost,
                                        posterThreshold: box.cost, posterCount: 1)
        cache.insert(box, for: "first")
        cache.insert(large, for: "hero")
        cache.insert(box, for: "later", prefetch: true)
        cache.insert(large, for: "upcoming", prefetch: true)
        XCTAssertTrue(cache.contains("first"))
        XCTAssertTrue(cache.contains("hero"))
        XCTAssertEqual(cache.usage.count, 2)
        cache.insert(box, for: "later")
        cache.insert(large, for: "upcoming")
        XCTAssertTrue(cache.contains("later"))
        XCTAssertTrue(cache.contains("upcoming"))
    }

    func testSuspensionSkipsNearbyRowsButStillAllowsForegroundReads() async throws {
        try await withImages { fixture in
            let row = ArtworkDemand()
            await fixture.pipeline.setBrowseSuspended(true)
            let skipped = await ArtworkDemand.$current.withValue(row) {
                await fixture.pipeline.imageBox(for: fixture.url, targetSize: fixture.size, scale: 1)
            }
            XCTAssertNil(skipped)
            XCTAssertEqual(FirstPaintProtocol.count(fixture.url), 0)
            row.setVisible(true)
            await fixture.gate.open()
            let visible = await fixture.pipeline.imageBox(for: fixture.url, targetSize: fixture.size, scale: 1, demand: row)
            XCTAssertNotNil(visible)
            XCTAssertEqual(FirstPaintProtocol.count(fixture.url), 1)
            let usage = await fixture.pipeline.decodedUsage
            XCTAssertEqual(usage.count, 0)
        }
    }

    func testOneHeldNearbyDecodeLeavesRoomForBothHeroAndFirstShelf() async throws {
        let queue = ImagePipeline.decodeQueue()
        let nearby = FirstPaintGate(), visible = FirstPaintGate()
        let box = try XCTUnwrap(ImagePipeline.decodeArtwork(data: FirstPaintProtocol.gif, maxPixel: 32))
        func submit(_ key: String, large: Bool = false, speculative: Bool) -> Task<CGImageBox?, Never> {
            Task {
                await queue.run(key: key, generation: 0, large: large,
                                priority: speculative ? .utility : .userInitiated, prefetch: speculative) {
                    if speculative { await nearby.wait() } else { await visible.wait() }
                    return box
                }
            }
        }
        let first = submit("below-fold", speculative: true)
        defer { first.cancel(); Task { await nearby.open(); await visible.open() } }
        try await eventually("One nearby decode should run") { await nearby.arrivals == 1 }
        let next = submit("upcoming", speculative: true)
        defer { next.cancel() }
        try await eventually("The second nearby decode should be registered") {
            await queue.waiterCount(for: "upcoming", generation: 0) == 1
        }
        let hero = submit("hero", large: true, speculative: false)
        let poster = submit("first-row", speculative: false)
        defer { hero.cancel(); poster.cancel() }
        try await eventually("Both visible requests must start while nearby work is held") {
            await visible.arrivals == 2
        }
        let active = await nearby.arrivals
        XCTAssertEqual(active, 1)
        await visible.open()
        await nearby.open()
        for request in [first, next, hero, poster] {
            let frame = await request.value
            XCTAssertTrue(frame === box)
        }
    }
}
