import XCTest
@testable import Fastio

/// Pure loadfile commands. No decoder, player, network or settings access.
final class EmbeddedPlaybackMemoryTests: XCTestCase {
    private let proxy = "http://127.0.0.1:43817/stream"
    private let mib: Int64 = 1_048_576

    private func command(_ bytes: Int64?, _ seconds: Double?, start: Double = 0) -> [String] {
        EmbeddedPlaybackMemory.loadCommand(url: proxy, start: start,
                                         proxyMemory: .init(sizeBytes: bytes, durationSeconds: seconds))
    }

    func testLowBitrateCeilingKeepsEightMiBOfHistoryAndDefaultDonation() {
        let expected = ["loadfile", proxy, "replace", "-1",
                        "cache=yes,cache-secs=10,demuxer-max-bytes=12MiB,demuxer-max-back-bytes=8MiB"]
        XCTAssertEqual(command(112_500_000, 100), expected)
        XCTAssertEqual(command(16 * mib, 130), expected)
        XCTAssertEqual(command(112_500_001, 100), [
            "loadfile", proxy, "replace", "-1",
            "cache=yes,cache-secs=10,demuxer-max-bytes=24MiB,demuxer-max-back-bytes=20MiB"
        ])
    }

    func testRemuxRatesKeepTenSecondsForwardAndFourBackwardRoundedUp() {
        XCTAssertEqual(command(600 * mib, 100).last,
                       "cache=yes,cache-secs=10,demuxer-max-bytes=60MiB,demuxer-max-back-bytes=24MiB")
        XCTAssertEqual(command(600 * mib + 1, 100).last,
                       "cache=yes,cache-secs=10,demuxer-max-bytes=61MiB,demuxer-max-back-bytes=25MiB")
        XCTAssertEqual(command(1200 * mib, 100).last,
                       "cache=yes,cache-secs=10,demuxer-max-bytes=120MiB,demuxer-max-back-bytes=48MiB")
    }

    func testExtremeAndMissingHintsLeaveNativeByteHeadroom() {
        let inputs: [(Int64?, Double?)] = [
            (nil, nil), (nil, 90), (100_000, nil), (-1, 100), (0, 100), (1, 100),
            (Int64.max, 0), (Int64.max, -1), (Int64.max, .nan), (Int64.max, .infinity),
            (Int64.max, .leastNonzeroMagnitude), (Int64.max, .greatestFiniteMagnitude),
            (1200 * mib + 1, 100)
        ]
        for (bytes, duration) in inputs {
            XCTAssertEqual(command(bytes, duration), ["loadfile", proxy, "replace", "-1", "cache=yes,cache-secs=10"])
        }
    }

    func testResumeSwitchAndRevertRemainSingleFileLocalCommands() {
        let original = command(100 * mib, 200, start: 17.25)
        XCTAssertEqual(original, [
            "loadfile", proxy, "replace", "-1",
            "start=17.250,cache=yes,cache-secs=10,demuxer-max-bytes=12MiB,demuxer-max-back-bytes=8MiB"
        ])
        let next = "http://127.0.0.1:51122/stream"
        XCTAssertEqual(EmbeddedPlaybackMemory.loadCommand(url: next, start: 25.125,
            proxyMemory: .init(sizeBytes: 1200 * mib, durationSeconds: 200)), [
                "loadfile", next, "replace", "-1",
                "start=25.125,cache=yes,cache-secs=10,demuxer-max-bytes=60MiB,demuxer-max-back-bytes=24MiB"
            ])
        XCTAssertEqual(command(100 * mib, 200, start: 17.25), original)
        for start in [-1, 0.999, .nan, .infinity] {
            XCTAssertEqual(command(nil, nil, start: start), command(nil, nil))
        }
    }

    func testOnlyAnExplicitHelperLoadCanChangePacketRetention() {
        XCTAssertEqual(EmbeddedPlaybackMemory.loadCommand(url: proxy, start: 0, proxyMemory: nil),
                       ["loadfile", proxy, "replace"])
        let policy = EmbeddedPlaybackMemory(sizeBytes: 40 * mib, durationSeconds: 100)
        for direct in [
            "file:///fixture.mkv", "https://example.invalid/video.mp4", "http://127.0.0.1:43817/other",
            "http://127.0.0.1.invalid:43817/stream", "http://localhost:43817/stream",
            "http://127.0.0.1/stream", "http://127.0.0.1:0/stream", "http://127.0.0.1:65536/stream",
            "http://name@127.0.0.1:43817/stream", proxy + "?x=y", proxy + "#example", proxy + "/extra"
        ] {
            XCTAssertEqual(EmbeddedPlaybackMemory.loadCommand(url: direct, start: 0, proxyMemory: policy),
                           ["loadfile", direct, "replace"])
            XCTAssertEqual(EmbeddedPlaybackMemory.loadCommand(url: direct, start: 1, proxyMemory: policy),
                           ["loadfile", direct, "replace", "-1", "start=1.000"])
        }
    }
}
