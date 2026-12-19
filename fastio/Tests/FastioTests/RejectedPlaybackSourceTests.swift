import XCTest
@testable import Fastio

@MainActor final class RejectedPlaybackSourceTests: XCTestCase {
    private let profile = UUID()

    private func scope(_ account: String = "viewer", resolver: String = "resolver") -> PlaybackSourceAttempt.Scope {
        .init(profile: profile, account: account, resolverAccount: resolver)
    }

    private func row(_ stream: Fastio.Stream, order: Int) -> ScoredStream {
        ScoredStream(stream: stream, addonName: "Fixture addon", addonLogo: nil, sourceOrder: order)
    }

    func testExactFailedPickYieldsNextCandidateAndManualChoiceStaysVisible() {
        let store = RejectedPlaybackSources()
        let first = Fastio.Stream(url: "https://example.invalid/addon/movie?token=old", title: "Same release")
        let renewed = Fastio.Stream(url: "https://example.invalid/addon/movie?token=new", title: "Same release")
        let other = Fastio.Stream(url: "https://example.invalid/addon/other", title: "Another cut")
        let rows = [row(first, order: 0), row(renewed, order: 1), row(other, order: 2)]
        var settings = StreamSelectionSettings()
        settings.autoplayMode = .firstStream
        store.reject(.init(first, scope: scope()), resolvedURL: "https://media.invalid/resolved/file", scope: scope())
        let matched = StreamSelectionProjection.autoplayCandidates(store.eligible(rows, scope: scope()), selection: settings)
        XCTAssertEqual(matched.map(\.stream), [renewed, other])
        XCTAssertEqual(StreamSelectionProjection.groups(rows, selection: settings, showAll: true).flatMap(\.streams).count, 3)
        XCTAssertTrue(store.excludes(Stream(url: "https://media.invalid/resolved/file"), scope: scope()))
        XCTAssertFalse(store.excludes(Stream(url: "https://media.invalid/resolved/other"), scope: scope()))
    }

    func testHeaderSensitiveLinkAndLaunchAccountIsolation() {
        let store = RejectedPlaybackSources()
        func source(_ headers: [String: String]) -> Fastio.Stream {
            var hints = BehaviorHints()
            hints.proxyHeaders = .init(request: headers)
            return Fastio.Stream(url: "https://fixture.invalid/movie", behaviorHints: hints)
        }
        let stream = source(["Authorization":"Bearer first", "X-Version":"two"])
        let attempt = PlaybackSourceAttempt(stream, scope: scope())
        store.reject(attempt, resolvedURL: stream.url!, scope: scope("next"))
        XCTAssertFalse(store.excludes(stream, scope: scope()))
        store.reject(attempt, resolvedURL: stream.url!, scope: scope())
        XCTAssertTrue(store.excludes(source(["x-version":"two", "authorization":"Bearer first"]), scope: scope()))
        XCTAssertFalse(store.excludes(source(["Authorization":"Bearer second", "X-Version":"two"]), scope: scope()))
        XCTAssertFalse(store.excludes(stream, scope: scope("next")))
        XCTAssertFalse(store.excludes(stream, scope: scope(resolver: "different")))
        XCTAssertFalse(store.excludes(stream, scope: .init(profile: UUID(), account: "viewer", resolverAccount: "resolver")))
        store.confirmed(attempt)
        XCTAssertFalse(store.excludes(stream, scope: scope()))
    }

    func testExpiredHoldAndSelectedPackFileAndRefreshedLink() {
        var time = 100.0
        let store = RejectedPlaybackSources(now: { time })
        let first = Fastio.Stream(infoHash: String(repeating: "a", count: 40), fileIdx: 7)
        let other = Fastio.Stream(infoHash: first.infoHash, fileIdx: 8)
        let direct = Fastio.Stream(url: "https://fixture.invalid/file?x=1", infoHash: first.infoHash, fileIdx: 7)
        store.reject(.init(first, scope: scope()), resolvedURL: direct.url!, scope: scope(), cacheKey: "shared-release-key")
        XCTAssertTrue(store.needsReprobe(cacheKey: "shared-release-key", scope: scope()))
        XCTAssertFalse(store.needsReprobe(cacheKey: "other", scope: scope()))
        XCTAssertFalse(store.needsReprobe(cacheKey: "shared-release-key", scope: scope("other")))
        XCTAssertTrue(store.excludes(first, scope: scope()))
        XCTAssertTrue(store.excludes(direct, scope: scope()))
        XCTAssertFalse(store.excludes(other, scope: scope()))
        let new = Fastio.Stream(url: "https://fixture.invalid/file?x=2", infoHash: first.infoHash, fileIdx: 7)
        XCTAssertFalse(store.excludes(new, scope: scope()))
        time += 300
        XCTAssertFalse(store.needsReprobe(cacheKey: "shared-release-key", scope: scope()))
        XCTAssertFalse(store.excludes(first, scope: scope()))
        XCTAssertFalse(store.excludes(direct, scope: scope()))
        store.reject(.init(direct, scope: scope()), resolvedURL: new.url!, scope: scope(), includeSelection: false)
        XCTAssertFalse(store.excludes(direct, scope: scope()))
        XCTAssertTrue(store.excludes(new, scope: scope()))
    }
}
