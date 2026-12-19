import XCTest
@testable import Fastio

final class HomeBannerTrailerTests: XCTestCase {
    func testCanonicalAddonTrailerAndStreamMetadataDecode() throws {
        let rows = [
            #"{"id":"tt1","type":"movie","name":"Title","trailers":[{"source":"dQw4w9WgXcQ","type":"Trailer"}]}"#,
            #"{"id":"tt1","type":"series","name":"Title","trailerStreams":[{"ytId":"dQw4w9WgXcQ"}]}"#
        ]
        for row in rows {
            let title = try JSONDecoder().decode(MediaItem.self, from: Data(row.utf8))
            XCTAssertEqual(HomeBannerTrailer.embeddedKey(in: title), "dQw4w9WgXcQ")
            let roundTrip = try JSONDecoder().decode(MediaItem.self, from: JSONEncoder().encode(title))
            XCTAssertEqual(HomeBannerTrailer.embeddedKey(in: roundTrip), "dQw4w9WgXcQ")
        }
    }

    func testArbitraryStreamsAndInvalidTrailerIDsCannotBecomeBannerVideo() throws {
        let row = #"{"id":"tt1","name":"Title","stream":{"url":"https://example.test/movie.mp4"},"trailerStreams":[{"url":"https://example.test/video.mp4"},{"ytId":"12345';alert()"}],"trailers":[{"source":"dQw4w9WgXcQ","type":"Interview"}]}"#
        let title = try JSONDecoder().decode(MediaItem.self, from: Data(row.utf8))
        XCTAssertNil(HomeBannerTrailer.embeddedKey(in: title))
        XCTAssertNil(HomeBannerTrailer.videoKey("abcd/efghij"))
    }

    func testOfficialYouTubeLinksResolveOnlyToAnID() {
        for link in ["https://youtu.be/dQw4w9WgXcQ?t=7", "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
                     "https://www.youtube-nocookie.com/embed/dQw4w9WgXcQ"] {
            XCTAssertEqual(HomeBannerTrailer.videoKey(link), "dQw4w9WgXcQ")
        }
        XCTAssertNil(HomeBannerTrailer.videoKey("https://youtube.com.example.org/watch?v=dQw4w9WgXcQ"))
        XCTAssertNil(HomeBannerTrailer.videoKey("https://youtu.be/dQw4w9WgXcQ/other"))
    }

    func testAutoplayIsOptInAndRespectsReduceMotion() throws {
        let encoded = try JSONEncoder().encode(HomePreferences())
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        old.removeValue(forKey: "autoplayBannerTrailers")
        let restored = try JSONDecoder().decode(HomePreferences.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertFalse(restored.playsBannerTrailers)
        XCTAssertFalse(HomeBannerTrailer.shouldRequest(active: true, visible: true, movieActive: false, explicit: false, automatic: false, reduceMotion: false))
        XCTAssertFalse(HomeBannerTrailer.shouldRequest(active: true, visible: true, movieActive: false, explicit: false, automatic: true, reduceMotion: true))
        XCTAssertTrue(HomeBannerTrailer.shouldRequest(active: true, visible: true, movieActive: false, explicit: true, automatic: false, reduceMotion: true))
    }

    func testOffscreenCoveredAndPlayingMovieSuppressManualAndAutomaticRequests() {
        for flags in [(false, true, false), (true, false, false), (true, true, true)] {
            XCTAssertFalse(HomeBannerTrailer.shouldRequest(active: flags.0, visible: flags.1, movieActive: flags.2,
                explicit: true, automatic: true, reduceMotion: false))
        }
    }
}
