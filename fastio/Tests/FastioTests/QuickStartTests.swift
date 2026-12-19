import XCTest
@testable import Fastio

final class QuickStartTests: XCTestCase {
    private func stream(_ file: String, gb: Double, url: String, cached: Bool = true) -> Fastio.Stream {
        var hints = BehaviorHints()
        hints.filename = file
        hints.videoSize = Int64(gb * 1_000_000_000)
        hints.cached = cached
        return Fastio.Stream(url: url, name: "TorBox", behaviorHints: hints)
    }

    func testLargePickStartsOnTheBiggestDecent1080pSource() {
        let pick = stream("Film.2160p.Remux.mkv", gb: 60, url: "https://a/pick")
        let small = stream("Film.1080p.WEB.mkv", gb: 3, url: "https://a/small")
        let decent = stream("Film.1080p.BluRay.mkv", gb: 7, url: "https://a/decent")
        let tooBig = stream("Film.1080p.Remux.mkv", gb: 25, url: "https://a/big")
        let start = QuickStart.startSource(for: pick, among: [pick, small, decent, tooBig])
        XCTAssertEqual(start?.url, "https://a/decent")
    }

    func testManualLargePickIsAuthoritative() {
        let pick = stream("Film.2160p.Remux.mkv", gb: 60, url: "https://a/pick")
        let starter = stream("Film.1080p.WEB.mkv", gb: 4, url: "https://a/starter")
        XCTAssertNil(QuickStart.startSource(for: pick, among: [starter], automatic: false))
        XCTAssertEqual(QuickStart.startSource(for: pick, among: [starter], automatic: true)?.url, starter.url)
    }

    func testModeratePickPlaysDirectly() {
        let pick = stream("Film.1080p.BluRay.mkv", gb: 9, url: "https://a/pick")
        let other = stream("Film.1080p.WEB.mkv", gb: 3, url: "https://a/other")
        XCTAssertNil(QuickStart.startSource(for: pick, among: [pick, other]))
    }

    func testCachedPickNeverStartsOnAnUncachedSource() {
        let pick = stream("Film.2160p.Remux.mkv", gb: 60, url: "https://a/pick")
        let uncached = stream("Film.1080p.WEB.mkv", gb: 4, url: "https://a/u", cached: false)
        XCTAssertNil(QuickStart.startSource(for: pick, among: [pick, uncached]))
    }

    func testUnknownSizesAndHashOnlyStreamsAreSkipped() {
        var unsized = BehaviorHints()
        unsized.filename = "Film.2160p.Remux.mkv"
        let pick = Fastio.Stream(url: "https://a/pick", name: "TorBox", behaviorHints: unsized)
        let decent = stream("Film.1080p.WEB.mkv", gb: 4, url: "https://a/d")
        XCTAssertNil(QuickStart.startSource(for: pick, among: [pick, decent]))
    }
}
