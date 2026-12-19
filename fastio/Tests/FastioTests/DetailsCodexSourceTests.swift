import XCTest
@testable import Fastio

final class DetailsCodexSourceTests: XCTestCase {
    private func row(_ order: Int, _ file: String, provider: String = "A", cached: Bool = true) -> ScoredStream {
        var hints = BehaviorHints()
        hints.cached = cached
        hints.filename = file
        hints.videoSize = Int64(10_000_000_000 + order)
        return ScoredStream(stream: Stream(url: "https://example.invalid/\(order)", title: file, behaviorHints: hints),
                            addonName: provider, addonLogo: nil, sourceOrder: order)
    }

    private func request(_ selection: StreamSelectionSettings = StreamSelectionSettings()) -> DetailSourceQuery {
        let title = MediaItem(id: "tt15239678", type: .movie, name: "Dune: Part Two")
        let target = DetailSourceTarget(item: title, video: nil, profile: nil)
        return DetailSourceQuery(target: target, version: 1, selection: selection, displaySelection: selection)
    }

    func testHeaderFilterCountsRowsAndKeyboardUseOneProjection() {
        let large = row(1, "Dune.Part.Two.2024.2160p.REMUX.DV.mkv")
        let hd = row(2, "Dune.Part.Two.2024.1080p.WEB-DL.mkv")
        let small = row(3, "Dune.Part.Two.2024.720p.WEB-DL.mkv", provider: "B")
        let unknown = row(4, "Dune.Part.Two.2024.mkv", provider: "B")
        let result = DetailSourceProjection([small, hd, unknown, large], query: request())
        XCTAssertEqual(result.total, 4)
        XCTAssertEqual(result.hidden, 0)
        XCTAssertEqual(result.counts, ["2160p": 1, "1080p": 1, "720p": 1, "Other": 1])
        XCTAssertEqual(result.recommended?.id, large.id)
        XCTAssertEqual(result.facts[large.id]?.title, "4K Remux")
        XCTAssertEqual(result.groups.map(\.title), ["1080p", "720p", "Other"])
        XCTAssertEqual(result.groups.map(\.offset), [0, 1, 2])
        XCTAssertEqual(result.visibleIDs, [hd.id, small.id, unknown.id])
        XCTAssertNil(result.indices[large.id])
        XCTAssertEqual(result.indices[unknown.id], 2)
    }

    func testProviderAndSearchPrecedeResolutionAndShowAllRestoresHiddenRows() {
        var preferences = StreamSelectionSettings()
        preferences.cachedOnly = true
        let files = [row(0, "Film.2024.2160p.REMUX.mkv"), row(1, "Film.2024.720p.WEB-DL.mkv", provider: "B"),
                     row(2, "Film.2024.1080p.WEB-DL.mkv", provider: "B", cached: false)]
        var query = request(preferences)
        query.provider = "B"
        query.search = "  web-dl  "
        query.resolution = "1080p"
        let filtered = DetailSourceProjection(files, query: query)
        XCTAssertEqual(filtered.hidden, 1)
        XCTAssertEqual(filtered.total, 1)
        XCTAssertTrue(filtered.streams.isEmpty)
        XCTAssertNil(filtered.recommended)
        query.showAll = true
        let shown = DetailSourceProjection(files, query: query)
        XCTAssertEqual(shown.hidden, 0)
        XCTAssertEqual(shown.total, 2)
        XCTAssertEqual(shown.counts["720p"], 1)
        XCTAssertEqual(shown.streams.map(\.id), [files[2].id])
        XCTAssertEqual(shown.providers.map(\.streams.count), [1, 2])
    }

    func testMissingOrExternalSourcesRemainManualAndCannotWin() {
        let external = ScoredStream(stream: Stream(externalUrl: "https://example.invalid/info", title: "2160p"),
                                    addonName: "B", addonLogo: nil)
        let results = DetailSourceProjection([external], query: request())
        XCTAssertEqual(results.total, 1)
        XCTAssertNil(results.recommended)
        XCTAssertEqual(results.visibleIDs, [external.id])
        let empty = DetailSourceProjection([], query: request())
        XCTAssertFalse(empty.request == nil)
        XCTAssertEqual(empty.total, 0)
        XCTAssertNil(empty.recommended)
        XCTAssertTrue(empty.groups.isEmpty)
    }

    func testLargeBatchCapAndAllSourcesHaveNoDuplicateBestRow() {
        let files = (0..<157).map { row($0, "Dune.Part.Two.2024.2160p.BDRemux.HEVC.\($0).mkv") }
        var preferences = StreamSelectionSettings()
        preferences.resultLimit = 100
        var query = request(preferences)
        let limited = DetailSourceProjection(files, query: query)
        XCTAssertEqual(limited.total, 100)
        XCTAssertEqual(limited.hidden, 57)
        XCTAssertEqual(limited.visible.count, 99)
        XCTAssertEqual(limited.facts.count, 17)
        query.showAll = true
        let all = DetailSourceProjection(files, query: query)
        XCTAssertEqual(all.total, 157)
        XCTAssertEqual(all.hidden, 0)
        XCTAssertEqual(all.visible.count, 156)
        XCTAssertEqual(Set(all.visibleIDs + [all.recommended?.id].compactMap { $0 }), Set(files.map(\.id)))
    }

    func testScoreModeRespectsPreferencesAndHasOneRankedGroup() {
        let fidelity = row(0, "2160p UHD BluRay REMUX")
        let compact = row(1, "1080p WEB-DL x265")
        var settings = StreamSelectionSettings()
        settings.sortMode = .preferenceScore
        settings.scoreProfile.picture = .compact
        let result = DetailSourceProjection([fidelity, compact], query: request(settings))
        XCTAssertEqual(result.recommended?.id, compact.id)
        XCTAssertEqual(result.visibleIDs, [fidelity.id])
        XCTAssertEqual(result.groups.map(\.id), ["ranked"])
        XCTAssertTrue(result.reason.contains("preference points"))
    }

    func testDetailedFactsPreserveCombinedFormatsAndRejectInvalidDuration() {
        var hints = BehaviorHints()
        hints.filename = "Dune.Part.Two.2024.UHD.2160p.BDRemux.DV.HDR10+.HEVC.TrueHD.Atmos.7.1-Group.mkv"
        hints.cached = true
        hints.videoSize = 78_400_000_000
        let facts = DetailSourceFacts(Stream(behaviorHints: hints))
        XCTAssertEqual(facts.summary, "4K Remux · Dolby Vision · HEVC")
        XCTAssertEqual(facts.subtitle, "TrueHD Atmos · 78.4 GB · Instant")
        XCTAssertEqual(facts.range, "DV HDR10+")
        XCTAssertEqual(facts.audio, "TrueHD Atmos 7.1")
        XCTAssertEqual(facts.averageBitrate(seconds: 167 * 60), "62.6 Mb/s")
        XCTAssertNil(facts.averageBitrate(seconds: nil))
        XCTAssertNil(facts.averageBitrate(seconds: 0))
        XCTAssertNil(facts.averageBitrate(seconds: .nan))
        XCTAssertNil(facts.averageBitrate(seconds: .infinity))
    }
}
