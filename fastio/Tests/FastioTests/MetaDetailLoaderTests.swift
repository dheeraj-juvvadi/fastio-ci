import XCTest
@testable import Fastio

@MainActor
final class MetaDetailLoaderTests: XCTestCase {
    private let seed = MediaItem(id: "tt-meta", type: .series, name: "Catalog", poster: "catalog-poster")
    private let profile = UUID()

    func testMetadataFailureKeepsCatalogAndRetryPublishesEpisodes() async {
        let loader = MetaDetailLoader(item: seed)
        await loader.load(profileID: profile, currentProfileID: { self.profile }, requests: [{ throw TestFailure.failed }])
        XCTAssertEqual(loader.item, seed)
        XCTAssertNotNil(loader.errorMessage)
        let full = MediaItem(id: seed.id, type: .series, name: "Full", videos: [Video(id: "tt-meta:1:1")])
        await loader.load(profileID: profile, currentProfileID: { self.profile }, requests: [{ full }], force: true)
        XCTAssertEqual(loader.item.videos?.count, 1)
        XCTAssertEqual(loader.item.poster, "catalog-poster")
        XCTAssertNil(loader.errorMessage)
        XCTAssertFalse(loader.isLoading)
    }

    func testFailedAndEmptyProvidersFallThroughToWorkingMetadata() async {
        let loader = MetaDetailLoader(item: seed)
        var calls = 0
        await loader.load(profileID: profile, currentProfileID: { self.profile }, requests: [
            { calls += 1; throw TestFailure.failed },
            { calls += 1; return nil },
            { calls += 1; return MediaItem(id: "tt-meta", type: .series, name: "Third provider") }
        ])
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(loader.item.name, "Third provider")
        XCTAssertNil(loader.errorMessage)
    }

    func testCancelledResponseDoesNotPublishAndSameProfileCanLoadAgain() async {
        let loader = MetaDetailLoader(item: seed)
        let gate = MetadataGate()
        let task = Task { await loader.load(profileID: profile, currentProfileID: { self.profile }, requests: [{ await gate.fetch() }]) }
        await fulfillment(of: [gate.requested], timeout: 2)
        task.cancel()
        gate.finish(MediaItem(id: seed.id, type: .series, name: "Cancelled response"))
        await task.value
        XCTAssertEqual(loader.item, seed)
        XCTAssertNil(loader.errorMessage)
        XCTAssertFalse(loader.isLoading)
        await loader.load(profileID: profile, currentProfileID: { self.profile }, requests: [{
            MediaItem(id: "tt-meta", type: .series, name: "Returned screen")
        }])
        XCTAssertEqual(loader.item.name, "Returned screen")
    }

    func testOldRetryCannotOverwriteNewResponseOrClearItsLoadingState() async {
        let loader = MetaDetailLoader(item: seed)
        let first = MetadataGate(), second = MetadataGate()
        let old = Task { await loader.load(profileID: profile, currentProfileID: { self.profile }, requests: [{ await first.fetch() }]) }
        await fulfillment(of: [first.requested], timeout: 2)
        let retry = Task { await loader.load(profileID: profile, currentProfileID: { self.profile }, requests: [{ await second.fetch() }], force: true) }
        await fulfillment(of: [second.requested], timeout: 2)
        first.finish(MediaItem(id: seed.id, type: .series, name: "Old request"))
        await old.value
        XCTAssertTrue(loader.isLoading)
        XCTAssertEqual(loader.item, seed)
        second.finish(MediaItem(id: seed.id, type: .series, name: "New request"))
        await retry.value
        XCTAssertEqual(loader.item.name, "New request")
        XCTAssertFalse(loader.isLoading)
    }

    func testProfileChangeRejectsOldResponseAndReloadsCatalogSeed() async {
        let loader = MetaDetailLoader(item: seed)
        var active = profile
        let gate = MetadataGate()
        let old = Task { await loader.load(profileID: profile, currentProfileID: { active }, requests: [{ await gate.fetch() }]) }
        await fulfillment(of: [gate.requested], timeout: 2)
        active = UUID()
        await loader.load(profileID: active, currentProfileID: { active }, requests: [{
            MediaItem(id: "tt-meta", type: .series, name: "New profile", poster: "new-poster")
        }])
        gate.finish(MediaItem(id: seed.id, type: .series, name: "Old profile", poster: "private-poster"))
        await old.value
        XCTAssertEqual(loader.item.name, "New profile")
        XCTAssertEqual(loader.item.poster, "new-poster")
        XCTAssertNil(loader.errorMessage)
        XCTAssertFalse(loader.isLoading)
    }

    func testProfileChangeWithoutReplacementDiscardsResponseAndAllowsRetry() async {
        let loader = MetaDetailLoader(item: seed)
        var active = profile
        let gate = MetadataGate()
        let old = Task { await loader.load(profileID: profile, currentProfileID: { active }, requests: [{ await gate.fetch() }]) }
        await fulfillment(of: [gate.requested], timeout: 2)
        active = UUID()
        gate.finish(MediaItem(id: seed.id, type: .series, name: "Wrong profile"))
        await old.value
        XCTAssertEqual(loader.item, seed)
        XCTAssertFalse(loader.isLoading)
        await loader.load(profileID: active, currentProfileID: { active }, requests: [{
            MediaItem(id: "tt-meta", type: .series, name: "Correct profile")
        }])
        XCTAssertEqual(loader.item.name, "Correct profile")
    }

    func testNoProvidersShowsRecoverableErrorAndDoesNotStayLoading() async {
        let loader = MetaDetailLoader(item: seed)
        await loader.load(profileID: profile, currentProfileID: { self.profile }, requests: [])
        XCTAssertEqual(loader.item, seed)
        XCTAssertEqual(loader.errorMessage, "No installed addon provides metadata for this title.")
        XCTAssertFalse(loader.isLoading)
    }

    func testSuccessfulLoadIsCoalescedUntilExplicitRetry() async {
        let loader = MetaDetailLoader(item: seed)
        var calls = 0
        let fetch: MetaDetailLoader.Request = { calls += 1; return self.seed }
        await loader.load(profileID: profile, currentProfileID: { self.profile }, requests: [fetch])
        await loader.load(profileID: profile, currentProfileID: { self.profile }, requests: [fetch])
        XCTAssertEqual(calls, 1)
        await loader.load(profileID: profile, currentProfileID: { self.profile }, requests: [fetch], force: true)
        XCTAssertEqual(calls, 2)
    }
}

private enum TestFailure: Error { case failed }

@MainActor
private final class MetadataGate {
    let requested = XCTestExpectation(description: "metadata requested")
    private var response: CheckedContinuation<MediaItem?, Never>?
    private var finished = false
    private var result: MediaItem?

    func fetch() async -> MediaItem? {
        requested.fulfill()
        if finished { return result }
        return await withCheckedContinuation { response = $0 }
    }

    func finish(_ item: MediaItem?) {
        finished = true
        result = item
        response?.resume(returning: item)
        response = nil
    }
}
