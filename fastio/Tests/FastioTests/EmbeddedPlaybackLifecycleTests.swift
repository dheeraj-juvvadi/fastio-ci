import XCTest
@testable import Fastio

@MainActor
final class EmbeddedPlaybackLifecycleTests: XCTestCase {
    private func session(resume: Double = 0, duration: Double? = 1000,
                         states: @escaping (PlaybackState) -> Void) -> EmbeddedPlaybackSession {
        let identity = PlaybackIdentity(itemID: "embedded-lifecycle-fixture", mediaType: .movie,
            title: "Fixture", resumeSeconds: resume, durationSeconds: duration)
        return EmbeddedPlaybackSession(url: URL(string: "https://example.invalid/fixture")!,
            identity: identity, source: nil, torrentID: nil, fileID: nil, torboxKey: "",
            properties: [:], script: nil, timeline: nil,
            onState: states, onTelemetry: { _ in }, onNext: {}, onAnotherSource: {},
            hooks: PlaybackTestHooks(events: AsyncStream { $0.finish() }))
    }

    func testKeepOpenPrematureEOFReportsFailureWithoutEndFile() {
        var states: [PlaybackState] = []
        let player = session { states.append($0) }
        player.start()
        player.handle("playback-restart", nil)
        player.handle("eof-reached", true)
        guard case .failed = states.last else { return XCTFail("EOF must not remain playing") }
        let terminalCount = states.count
        player.handle("end-file", "eof")
        player.handle("playback-restart", nil)
        XCTAssertEqual(states.count, terminalCount, "Queued events cannot revive a terminated session")
    }

    func testResumeNearEndWithoutAnyFrameIsFailure() {
        var states: [PlaybackState] = []
        let player = session(resume: 998) { states.append($0) }
        player.start()
        player.handle("pause", true)
        player.handle("eof-reached", true)
        guard case .failed = states.last else { return XCTFail("Resume metadata cannot count as playback") }
    }

    func testUnknownDurationCanFinishAfterPlayback() {
        var states: [PlaybackState] = []
        let player = session(duration: nil) { states.append($0) }
        player.start()
        player.handle("playback-restart", nil)
        player.handle("end-file", "eof")
        XCTAssertEqual(states.last, .idle)
    }

    func testInitialFalseEOFDoesNotFinishOrClaimPlayback() {
        var states: [PlaybackState] = []
        let player = session { states.append($0) }
        player.start()
        player.handle("eof-reached", false)
        player.handle("eof-reached", nil)
        XCTAssertEqual(states, [.buffering])
        player.stop()
        player.start()
        player.handle("playback-restart", nil)
        XCTAssertEqual(states, [.buffering])
    }
}
