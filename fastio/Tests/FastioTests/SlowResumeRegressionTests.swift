import XCTest
@testable import Fastio

/// Pure decisions behind a slow or truncated resume. No player, no network.
final class SlowResumeRegressionTests: XCTestCase {
    private let proxy = "http://127.0.0.1:43817/stream"
    // 91.67 GB over 2 h 46 min is about 73 Mbps.
    private let remux = EmbeddedPlaybackMemory(sizeBytes: 91_668_692_116, durationSeconds: 10_020)
    private let reserve = "cache-pause-initial=yes,cache-pause-wait=2"

    private func options(start: Double, supply: Double?, memory: EmbeddedPlaybackMemory? = nil, url: String? = nil) -> String {
        EmbeddedPlaybackMemory.loadCommand(url: url ?? proxy, start: start, proxyMemory: memory ?? remux,
                                           supplyBps: supply).last ?? ""
    }

    func testOnlyAResumeOnAMeasuredSlowConnectionWaitsForAReserve() {
        XCTAssertTrue(options(start: 4_000, supply: 20_500_000).hasSuffix(reserve))
        XCTAssertFalse(options(start: 4_000, supply: 120_000_000).contains("cache-pause"))
        XCTAssertFalse(options(start: 4_000, supply: nil).contains("cache-pause"), "no measurement, no delay")
        XCTAssertFalse(options(start: 0, supply: 20_500_000).contains("cache-pause"))
        for invalid in [0, -1, .nan, .infinity] as [Double] {
            XCTAssertFalse(options(start: 4_000, supply: invalid).contains("cache-pause"))
        }
        let small = EmbeddedPlaybackMemory(sizeBytes: 2_000_000_000, durationSeconds: 7_200)
        XCTAssertFalse(options(start: 4_000, supply: 20_500_000, memory: small).contains("cache-pause"))
        let unknown = EmbeddedPlaybackMemory(sizeBytes: nil, durationSeconds: 7_200)
        XCTAssertFalse(options(start: 4_000, supply: 1_000, memory: unknown).contains("cache-pause"))
        XCTAssertFalse(options(start: 4_000, supply: 1_000, url: "https://example.invalid/a.mkv").contains("cache-pause"))
    }

    func testTruncatedFileHasItsOwnReasonAndNeverHidesADefiniteOne() {
        XCTAssertEqual(NvpOriginHealth(["source_truncated_bytes": 3_814_113]).sourceIssue, .truncated)
        XCTAssertNil(NvpOriginHealth(["source_truncated_bytes": 0]).sourceIssue)
        XCTAssertNil(NvpOriginHealth([:]).sourceIssue)
        let transport = NvpOriginHealth(["source_truncated_bytes": 10,
                                         "origin_down": ["reason": "origin transport failed"]])
        XCTAssertEqual(transport.sourceIssue, .transport)
        XCTAssertFalse(NvpOriginHealth(["source_truncated_bytes": 10]).down, "incomplete is not unreachable")
        XCTAssertTrue(ProviderSourceIssue.truncated.message.contains("beginning"))
    }

    func testMeasuredSupplyIsReadFromTheHelper() {
        XCTAssertEqual(NvpOriginHealth(["recent_supply_bps": 20_500_000]).recentSupplyBps, 20_500_000)
        XCTAssertNil(NvpOriginHealth(["recent_supply_bps": 0]).recentSupplyBps)
        XCTAssertNil(NvpOriginHealth([:]).recentSupplyBps)
    }

    func testRefusedReadsAndStarvedSocketsReachTheSafeLog() {
        XCTAssertEqual(DaemonDiagnostic.safeLine("nvp: client-416 start=130695 real_end=130692 advertised=130696 missing=3"),
                       "client-416 start=130695 real_end=130692 advertised=130696 missing=3")
        XCTAssertEqual(DaemonDiagnostic.safeLine("nvp: starved-lane start=1 at=2 limit=3 assist=1 Bps=2562500"),
                       "starved-lane start=1 at=2 limit=3 assist=1 Bps=2562500")
        XCTAssertNil(DaemonDiagnostic.safeLine("nvp: open-warm result=https://example.invalid/key"))
    }

    func testCurrentReasonOutranksAnOldConnectionFault() {
        XCTAssertEqual(ProviderSourceIssue.explaining(current: .truncated, remembered: .transport), .truncated)
        XCTAssertEqual(ProviderSourceIssue.explaining(current: nil, remembered: .transport), .transport)
        XCTAssertEqual(ProviderSourceIssue.explaining(current: .truncated, remembered: .placeholder), .placeholder)
        XCTAssertNil(ProviderSourceIssue.explaining(current: nil, remembered: nil))
    }

    /// While the helper is asked why the file ended, a seek back must not put a
    /// finished session on screen again.
    @MainActor
    func testNothingRevivesPlaybackWhileItsEndIsExplained() async throws {
        var states: [PlaybackState] = []
        let gate = AsyncStream<Void>.makeStream()
        let player = EmbeddedPlaybackSession(url: URL(string: "https://example.invalid/fixture")!,
            identity: PlaybackIdentity(itemID: "early-end-fixture", mediaType: .movie, title: "Fixture",
                                       resumeSeconds: 0, durationSeconds: 1000),
            source: nil, torrentID: nil, fileID: nil, torboxKey: "", properties: [:], script: nil, timeline: nil,
            onState: { states.append($0) }, onTelemetry: { _ in }, onNext: {}, onAnotherSource: {},
            hooks: PlaybackTestHooks(events: AsyncStream { $0.finish() }, sourceIssue: {
                for await _ in gate.stream { break }
                return .truncated
            }))
        player.start()
        player.handle("playback-restart", nil)
        player.handle("eof-reached", true)
        let count = states.count
        player.handle("playback-restart", nil)
        XCTAssertEqual(states.count, count)
        gate.continuation.yield()
        let deadline = ContinuousClock.now + .seconds(3)
        while states.count == count, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        guard case .failed(let message) = states.last else { return XCTFail("the early end was never reported") }
        XCTAssertEqual(message, ProviderSourceIssue.truncated.message)
    }
}
