import XCTest
@testable import Fastio

final class LocalSkipDecoderTests: XCTestCase {
    func testMpvLookupOrder() {
        let present: Set<String> = ["/custom/mpv", "/usr/local/bin/mpv", "/x/bin/mpv"]
        let exists = { present.contains($0) }
        XCTAssertEqual(LocalSkipDecoder.mpvPath(environment: ["FASTIO_MPV": "/custom/mpv", "PATH": "/x/bin"],
                                                isExecutable: exists), "/custom/mpv")
        XCTAssertEqual(LocalSkipDecoder.mpvPath(environment: ["FASTIO_MPV": "/missing", "PATH": "/x/bin"],
                                                isExecutable: exists), "/usr/local/bin/mpv")
        XCTAssertEqual(LocalSkipDecoder.mpvPath(environment: ["PATH": "/x/bin"],
                                                isExecutable: { $0 == "/x/bin/mpv" }), "/x/bin/mpv")
        XCTAssertNil(LocalSkipDecoder.mpvPath(environment: [:], isExecutable: { _ in false }))
    }

    func testArgumentsCarryCacheOnlyHeaderAndWindow() {
        let url = URL(string: "http://127.0.0.1:5555/media")!
        let audio = LocalSkipDecoder.audioArguments(input: url.absoluteString, start: 12.5, length: 600)
        XCTAssertTrue(audio.contains("--http-header-fields=X-Nvp-Cache-Only: 1"))
        XCTAssertTrue(audio.contains("--start=12.500") && audio.contains("--length=600.000"))
        XCTAssertTrue(audio.contains("--vid=no") && audio.contains("--o=-"))
        XCTAssertEqual(audio.last, url.absoluteString)
        let video = LocalSkipDecoder.keyframeArguments(input: url.absoluteString, start: 1200, length: 360, metadata: "/tmp/k.txt")
        XCTAssertTrue(video.contains("--http-header-fields=X-Nvp-Cache-Only: 1"))
        XCTAssertTrue(video.contains("--vd-lavc-skipframe=nonkey") && video.contains("--aid=no") && video.contains("--vd-lavc-threads=1"))
        XCTAssertTrue(video.contains { $0.hasPrefix("--vf=lavfi=[") && $0.hasSuffix("file=/tmp/k.txt]") })
    }

    private func mpv() throws -> String {
        guard let path = LocalSkipDecoder.mpvPath() else { throw XCTSkip("mpv not installed") }
        return path
    }

    func testRealMpvFingerprintsTheRequestedWindow() async throws {
        let mpv = try mpv()
        let source = "av://lavfi:sine=frequency=330:beep_factor=3:duration=30"
        let fp = await LocalSkipDecoder.fingerprint(mpv: mpv, input: source, start: 10, length: 10)
        XCTAssertNotNil(fp)
        XCTAssertEqual(fp?.start, 10)
        XCTAssertEqual((fp?.end ?? 0) - 10, 10, accuracy: 1.5)
    }

    func testShortWindowIsNoResult() async throws {
        let mpv = try mpv()
        let source = "av://lavfi:sine=frequency=330:duration=30"
        let fp = await LocalSkipDecoder.fingerprint(mpv: mpv, input: source, start: 10, length: 60)
        XCTAssertNil(fp, "20 s decoded of a 60 s window must not count")
    }

    func testCancellationStopsTheDecoder() async throws {
        let mpv = try mpv()
        let source = "av://lavfi:sine=frequency=330:duration=3600"
        let started = Date()
        let task = Task { await LocalSkipDecoder.fingerprint(mpv: mpv, input: source, start: 0, length: 3600) }
        try await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        let result = await task.value
        XCTAssertNil(result)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }
}
