import XCTest
@testable import Fastio

final class PlayLabelTests: XCTestCase {
    private func item(_ type: MediaType, runtime: String? = nil) -> MediaItem {
        MediaItem(id: type == .movie ? "tt1" : "tt2", type: type, name: "Title", runtime: runtime)
    }

    func testMovieNotStarted() {
        let value = playLabel(for: item(.movie, runtime: "145"), progress: nil)
        XCTAssertEqual(value.title, "Play")
        XCTAssertEqual(value.subtitle, "Movie · 2h 25m")
        XCTAssertNil(value.fraction)
    }

    func testMovieInProgress() {
        let progress = PlayProgress(runtimeMinutes: 145, minutesLeft: 72, fraction: 0.5)
        let value = playLabel(for: item(.movie, runtime: "145"), progress: progress)
        XCTAssertEqual(value.title, "Resume")
        XCTAssertEqual(value.subtitle, "1h 12m left")
        XCTAssertEqual(value.fraction, 0.5)
    }

    func testSeriesNotStarted() {
        let progress = PlayProgress(season: 1, episode: 1)
        let value = playLabel(for: item(.series), progress: progress)
        XCTAssertEqual(value.title, "Play")
        XCTAssertEqual(value.subtitle, "S1 · E1")
        XCTAssertNil(value.fraction)
    }

    func testSeriesMidEpisode() {
        let progress = PlayProgress(season: 4, episode: 3, minutesLeft: 23, fraction: 0.2)
        let value = playLabel(for: item(.series), progress: progress)
        XCTAssertEqual(value.title, "Resume")
        XCTAssertEqual(value.subtitle, "S4 · E3 · 23 min left")
        XCTAssertEqual(value.fraction, 0.2)
    }

    func testSeriesLastEpisodeFinished() {
        let progress = PlayProgress(season: 4, episode: 3, lastEpisodeFinished: true,
                                    nextSeason: 4, nextEpisode: 4)
        let value = playLabel(for: item(.series), progress: progress)
        XCTAssertEqual(value.title, "Play next")
        XCTAssertEqual(value.subtitle, "S4 · E4")
        XCTAssertNil(value.fraction)
    }

    func testRuntimeUnknownDropsTheMissingPart() {
        let movie = playLabel(for: item(.movie), progress: nil)
        XCTAssertEqual(movie.subtitle, "Movie")
        XCTAssertFalse(movie.subtitle?.hasSuffix("·") ?? true)

        let series = playLabel(for: item(.series), progress: PlayProgress(season: 4, episode: 3,
                                                                          minutesLeft: 23, fraction: 0.2))
        XCTAssertEqual(series.subtitle, "S4 · E3 · 23 min left")
    }

    func testRuntimeParsingAcceptsTheAddonForms() {
        XCTAssertEqual(runtimeMinutes(from: "145"), 145)
        XCTAssertEqual(runtimeMinutes(from: "145 min"), 145)
        XCTAssertEqual(runtimeMinutes(from: "2h 25m"), 145)
        XCTAssertEqual(runtimeMinutes(from: "1h"), 60)
        XCTAssertNil(runtimeMinutes(from: nil))
    }
}
