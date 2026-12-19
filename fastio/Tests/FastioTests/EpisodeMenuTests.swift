import XCTest
@testable import Fastio

final class EpisodeMenuTests: XCTestCase {
    func testUnwatchedEpisodeMenuLeadsWithPlay() {
        let entries = EpisodeMenu.entries(isWatched: false, previousAreWatched: false)
        XCTAssertEqual(entries.map(\.title), [
            "Play",
            "Choose source…",
            "Mark watched",
            "Mark previous episodes watched"
        ])
        XCTAssertEqual(entries.map(\.action), [
            .play,
            .playManually,
            .toggleWatched,
            .markPreviousWatched
        ])
    }

    func testAllPreviousWatchedOffersUndo() {
        XCTAssertEqual(EpisodeMenu.entries(isWatched: false, previousAreWatched: true).last?.title,
                       "Mark previous episodes unwatched")
    }

    func testFirstEpisodeHidesSeasonMarkAndWatchedTogglesLabel() {
        let entries = EpisodeMenu.entries(isWatched: true, previousAreWatched: nil)
        XCTAssertEqual(entries.map(\.title), ["Play", "Choose source…", "Mark unwatched"])
        XCTAssertFalse(entries.contains { $0.action == .markPreviousWatched })
    }
}
