import XCTest
@testable import Fastio

@MainActor final class PosterHoverPreviewTests: XCTestCase {
    private let item = MediaItem(id: "tt1", type: .movie, name: "Fixture")

    func testLegacyDefaultsAndProfileSettingsRoundTrip() throws {
        let decoded = try JSONDecoder().decode(PosterCustomization.self,
            from: JSONEncoder().encode(PosterCustomization()))
        XCTAssertTrue(decoded.previews.enabled)
        XCTAssertEqual(decoded.previews.delay, 2)
        XCTAssertFalse(decoded.previews.trailers)
        XCTAssertFalse(decoded.previews.sound)
        XCTAssertEqual(decoded.previews.start, 0)
        var configured = decoded
        configured.hoverPreview = .init(enabled: true, delaySeconds: 1.5, trailers: true, sound: true, startSeconds: 4)
        let roundTrip = try JSONDecoder().decode(PosterCustomization.self, from: JSONEncoder().encode(configured))
        XCTAssertEqual(roundTrip.previews, configured.previews)
        XCTAssertEqual(PosterHoverPreferences(delaySeconds: -4, startSeconds: 100).delay, 0.5)
        XCTAssertEqual(PosterHoverPreferences(startSeconds: 100).start, 5)
    }

    func testLeaveDuringDwellStartsNoResolutionAndShowsNoCard() async {
        var waiting: CheckedContinuation<Void, Never>?
        var requests = 0
        let session = PosterHoverSession(wait: { _ in await withCheckedContinuation { waiting = $0 } },
                                         resolve: { _ in requests += 1; return nil })
        let owner = UUID()
        session.begin(owner, item: item, preferences: .init(trailers: true), reduceMotion: false)
        for _ in 0..<1000 where waiting == nil { await Task.yield() }
        XCTAssertNotNil(waiting)
        session.leave(owner)
        waiting?.resume()
        await Task.yield()
        XCTAssertNil(session.presentation)
        XCTAssertEqual(requests, 0)
    }

    func testSupersededResolutionCannotReplaceWinningPosterOrKeepBannerSuspended() async {
        var pending: CheckedContinuation<String?, Never>?
        let session = PosterHoverSession(wait: { _ in }, resolve: { _ in await withCheckedContinuation { pending = $0 } })
        let a = UUID(), b = UUID()
        session.begin(a, item: item, preferences: .init(trailers: true), reduceMotion: false)
        for _ in 0..<1000 where pending == nil { await Task.yield() }
        XCTAssertTrue(session.reservesTrailer)
        session.begin(b, item: item, preferences: .init(), reduceMotion: false)
        pending?.resume(returning: "old-trailer")
        for _ in 0..<1000 where session.presentation?.owner != b { await Task.yield() }
        session.leave(a)
        XCTAssertEqual(session.presentation?.owner, b)
        XCTAssertNil(session.presentation?.videoID)
        XCTAssertFalse(session.reservesTrailer)
        session.leave(b)
        XCTAssertNil(session.presentation)
    }

    func testReduceMotionKeepsMetadataAndSuppressesAutomaticVideo() async {
        var resolved = false
        let session = PosterHoverSession(wait: { _ in }, resolve: { _ in resolved = true; return "video" })
        let owner = UUID()
        session.begin(owner, item: item, preferences: .init(trailers: true), reduceMotion: true)
        for _ in 0..<1000 where session.presentation == nil { await Task.yield() }
        XCTAssertEqual(session.presentation?.owner, owner)
        XCTAssertFalse(session.reservesTrailer)
        XCTAssertFalse(resolved)
    }

    func testUnavailableOrFinishedTrailerKeepsTheMetadataCardAndReleasesPlayer() async {
        let owner = UUID()
        for key in [nil, "dQw4w9WgXcQ"] as [String?] {
            let session = PosterHoverSession(wait: { _ in }, resolve: { _ in key })
            session.begin(owner, item: item, preferences: .init(trailers: true), reduceMotion: false)
            for _ in 0..<1000 where session.presentation == nil || session.presentation?.videoID != key || session.reservesTrailer != (key != nil) {
                await Task.yield()
            }
            XCTAssertEqual(session.presentation?.videoID, key)
            XCTAssertEqual(session.reservesTrailer, key != nil)
            session.finishTrailer(owner)
            XCTAssertEqual(session.presentation?.owner, owner)
            XCTAssertNil(session.presentation?.videoID)
            XCTAssertFalse(session.reservesTrailer)
        }
    }

    func testEmbedAppliesMuteAndStartTimeAndCapsOutOfRangeInput() throws {
        let muted = try XCTUnwrap(HomeTrailerPlayer.playerPage(videoID: "dQw4w9WgXcQ", muted: true, start: 0))
        XCTAssertTrue(muted.contains("start:0"))
        XCTAssertTrue(muted.contains("e.target.mute()"))
        let audible = try XCTUnwrap(HomeTrailerPlayer.playerPage(videoID: "dQw4w9WgXcQ", muted: false, start: 12))
        XCTAssertTrue(audible.contains("start:5"))
        XCTAssertTrue(audible.contains("e.target.unMute()"))
        XCTAssertNil(HomeTrailerPlayer.playerPage(videoID: "invalid", muted: false, start: 2))
    }
}
