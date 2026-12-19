import XCTest
@testable import Fastio

final class PreviewRenditionTests: XCTestCase {
    private let title = "Orbit.Fall.2026.2160p.REMUX.mkv"
    private func file(_ name: String = "Orbit Fall (2026) 720p.mkv", size: Int64? = 2_000_000_000,
                      cached: Bool = true, url: String? = "https://example.invalid/movie") -> Fastio.Stream {
        var hints = BehaviorHints()
        hints.cached = cached
        hints.filename = name
        hints.videoSize = size
        return Fastio.Stream(url: url, name: "TorBox", behaviorHints: hints)
    }

    func testSmallestMatchedCachedFileOnly() {
        let match = file(size: 999_999_999)
        XCTAssertEqual(PreviewRendition.select(filename: title, playingBytes: 88_000_000_000,
                       among: [file(), match, file(size: 200_000_000, cached: false)]), match)
        XCTAssertNil(PreviewRendition.select(filename: title, playingBytes: 4_000_000_000, among: [match]))
    }

    func testOnly720pCanReplaceThePlaybackFileForPreviews() {
        let preview = file()
        let smallerHD = file("Orbit.Fall.2026.1080p.mkv", size: 900_000_000)
        let smallerSD = file("Orbit.Fall.2026.480p.mkv", size: 500_000_000)
        for candidates in [[smallerHD, preview, smallerSD], [preview, smallerHD, smallerSD]] {
            XCTAssertEqual(PreviewRendition.select(filename: title, playingBytes: 88_000_000_000,
                           among: candidates), preview)
        }
        XCTAssertNil(PreviewRendition.select(filename: title, playingBytes: 88_000_000_000,
                     among: [smallerHD, smallerSD]))
    }

    func testRejectsUnverifiedOrDifferentReleases() {
        for candidate in [file("Orbit.Fall.2026.Extended.720p.mkv"), file("Orbit.Fall.2025.720p.mkv"),
                          file("Orbit.Fall.2026.Extended.1080p.mkv"), file("Orbit.Fall.2026.720p.mp4"),
                          file("Orbit.Fall.2025.1080p.mkv"), file("Different.2026.720p.mkv"),
                          file("Orbit.Fall.720p.mkv"), file(size: 5_000_000_000), file(size: nil),
                          file(url: nil), file(url: "http://example.invalid/movie"), file(cached: false)] {
            XCTAssertNil(PreviewRendition.select(filename: title, playingBytes: 88_000_000_000, among: [candidate]))
        }
    }
}
