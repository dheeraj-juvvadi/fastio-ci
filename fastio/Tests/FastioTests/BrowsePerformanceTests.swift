import XCTest
@testable import Fastio

@MainActor final class BrowsePerformanceTests: XCTestCase {
    private func sections(_ count: Int) -> [HomeCatalogSection] {
        let specs = (0..<count).map { AddonCatalog(type: "movie", id: "catalog-\($0)", extra: [CatalogExtra(name: "skip")]) }
        let addon = InstalledAddon(name: "Test", manifestURL: "https://fixture.invalid/manifest.json",
                                   manifest: AddonManifest(id: "fixture", name: "Fixture", types: ["movie"], resources: [], catalogs: specs))
        return HomeCatalogSection.sections(addons: [addon])
    }

    func testConcurrentPosterSizesShareOneByteFetchAndLaterUseMemory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        config.urlCache = nil
        let http = URLSession(configuration: config)
        let pipeline = ImagePipeline(directory: directory, session: http)
        let url = URL(string: "https://fixture.invalid/\(UUID())/poster.gif")!
        let gif = Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==")!
        StubURLProtocol.install { _ in .init(body: gif, stall: 0.12) }
        defer { StubURLProtocol.uninstall(); http.invalidateAndCancel() }

        for _ in 0..<2 {
            let successes = await withTaskGroup(of: Bool.self) { jobs in
                for px in [64, 128, 192, 256] {
                    jobs.addTask {
                        await pipeline.imageBox(for: url, targetSize: CGSize(width: px, height: px), scale: 1) != nil
                    }
                }
                var count = 0
                for await success in jobs where success { count += 1 }
                return count
            }
            XCTAssertEqual(successes, 4)
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testLibraryLooksUpWatchStateOnlyForSurvivingWatchedFilters() {
        let rows = (0..<1500).map { MediaItem(id: "tt\($0)", type: .movie, name: "Movie \($0)").toLibraryItem() }
        var lookups = 0
        func watched(_ row: Fastio.LibraryItem) -> Bool { lookups += 1; return row.id == "tt1499" }
        var filters = LibraryFilters()
        // The previous eager Bool argument evaluated every row's history.
        let previous = rows.filter { row in
            let mark = watched(row)
            return filters.includes(row, isWatched: mark)
        }
        XCTAssertEqual(previous.count, rows.count)
        XCTAssertEqual(lookups, 1500)
        lookups = 0
        XCTAssertEqual(rows.filter { filters.includes($0, isWatched: watched($0)) }.count, rows.count)
        XCTAssertEqual(lookups, 0)
        filters.query = "Movie 1499"
        filters.watched = true
        XCTAssertEqual(rows.filter { filters.includes($0, isWatched: watched($0)) }.map(\.id), ["tt1499"])
        XCTAssertEqual(lookups, 1)
    }

    func testShelfProjectionPreservesPinnedOrderCustomTitlesAndDisabledRows() {
        let catalogs = sections(80)
        let pin = UserCollection(id: "weekend", title: "Weekend", pinToTop: true)
        var preferences = HomePreferences()
        preferences.shelves = [.init(id: catalogs[12].id, title: "Curated"), .init(id: "collection/weekend"),
                               .init(id: catalogs[7].id, enabled: false), .init(id: catalogs[12].id)]
        let plan = HomeShelfLayout(preferences, available: catalogs + [catalogs[12]], pinned: [pin])
        XCTAssertEqual(Array(plan.ids.prefix(2)), [catalogs[12].id, "collection/weekend"])
        XCTAssertEqual(plan.catalogs[catalogs[12].id]?.title, "Curated")
        XCTAssertEqual(plan.collections["collection/weekend"]?.id, pin.id)
        XCTAssertNil(plan.catalogs[catalogs[7].id])
        XCTAssertEqual(plan.ids.count, 80)
    }

    func testClearingWhileDownloadingCancelsWaitersAndReplacementPopulatesCache() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        config.urlCache = nil
        let http = URLSession(configuration: config)
        let pipeline = ImagePipeline(directory: directory, session: http)
        let gif = Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==")!
        let started = expectation(description: "old request started")
        var attempt = 0
        StubURLProtocol.install { _ in
            attempt += 1
            if attempt == 1 { started.fulfill() }
            return .init(body: gif, stall: 0.12)
        }
        defer { StubURLProtocol.uninstall(); http.invalidateAndCancel() }
        let url = URL(string: "https://fixture.invalid/\(UUID()).gif")!
        let size = CGSize(width: 50, height: 50)
        let old = Task { await pipeline.imageBox(for: url, targetSize: size, scale: 1) }
        await fulfillment(of: [started], timeout: 2)
        await pipeline.clearDiskCache()
        let oldValue = await old.value
        XCTAssertNil(oldValue)
        let current = await pipeline.imageBox(for: url, targetSize: size, scale: 1)
        XCTAssertNotNil(current)
        let cached = await pipeline.imageBox(for: url, targetSize: size, scale: 1)
        XCTAssertTrue(current === cached)
        XCTAssertEqual(StubURLProtocol.requests.count, 2)
    }

    func testBackgroundIndexBudgetSurvivesRelaunchAndIncludesFailures() async {
        let profile = UUID(), key = "FastioWarmTests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: key)!
        defer { defaults.removePersistentDomain(forName: key) }
        var attempts = 0
        for _ in 0..<2 {
            await TitleIndexWarmer.warm(profile: profile, catalogs: sections(60), defaults: defaults,
                                        currentProfile: { profile }, playing: { false }, sleep: { _ in }) { section, skip in
                attempts += 1
                if section.catalog.id == "catalog-0" { throw URLError(.timedOut) }
                return [MediaItem(id: "\(section.id)-\(skip)", type: .movie, name: "Fixture")]
            }
        }
        XCTAssertEqual(attempts, 40)
    }

    func testWarmerRechecksProfileAfterPlaybackWaitAndStopsDuplicatePages() async {
        let profile = UUID(), key = "FastioWarmTests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: key)!
        defer { defaults.removePersistentDomain(forName: key) }
        var active = profile, playing = true, count = 0
        await TitleIndexWarmer.warm(profile: profile, catalogs: sections(1), defaults: defaults,
                                    currentProfile: { active }, playing: { playing }, sleep: { _ in
            active = UUID()
            playing = false
        }) { _,_ in count += 1; return [] }
        XCTAssertEqual(count, 0)
        count = 0
        await TitleIndexWarmer.warm(profile: active, catalogs: sections(1), defaults: defaults,
                                    currentProfile: { active }, playing: { false }, sleep: { _ in }) { _,_ in
            count += 1; return [MediaItem(id: "duplicate", type: .movie, name: "Fixture")]
        }
        XCTAssertEqual(count, 4)
    }
}
