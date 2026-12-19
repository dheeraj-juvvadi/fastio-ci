import XCTest
import SwiftUI
@testable import Fastio

final class LibraryPosterWallTests: XCTestCase {
    private let movie = Fastio.LibraryItem(id: "tmdb:693134", type: "movie", name: "Dune: Part Two",
                                    releaseInfo: "2024-03-01", genres: ["Science Fiction"], listKeys: ["saved"])
    private let show = Fastio.LibraryItem(id: "tmdb:95396", type: "series", name: "Severance")

    private func progress(_ item: Fastio.LibraryItem, minutes: Double = 72, duration: Double = 167) -> WatchHistoryEntry {
        WatchHistoryEntry(id: item.id, itemID: item.id, mediaType: item.type, title: item.name,
                          positionSeconds: minutes * 60, durationSeconds: duration * 60)
    }

    func testWallUsesOneStrideAtEveryWidth() {
        let desktop = LibraryWallLayout(width: 1440 - 76 - 96)
        XCTAssertEqual(desktop.count, 7)
        XCTAssertEqual(LibraryWallLayout(width: 390 - 32).count, 2)
        for width: CGFloat in [1, 260, 358, 500, 890, 1268, 1800] {
            let layout = LibraryWallLayout(width: width)
            XCTAssertGreaterThan(layout.cardWidth, 0)
            XCTAssertEqual(layout.columns.count, layout.count)
            XCTAssertEqual(layout.cardWidth * CGFloat(layout.count) + layout.gap * CGFloat(layout.count - 1),
                           width, accuracy: 0.0001)
        }
    }

    func testKeyboardKeepsTheColumnAndCanReachAShortLastRow() {
        let layout = LibraryWallLayout(width: 1268)
        XCTAssertEqual(layout.destination(from: 1, direction: .down, total: 9), 8)
        XCTAssertEqual(layout.destination(from: 6, direction: .down, total: 9), 8)
        XCTAssertEqual(layout.destination(from: 8, direction: .up, total: 9), 1)
        XCTAssertNil(layout.destination(from: 8, direction: .right, total: 9))
        XCTAssertNil(layout.destination(from: 0, direction: .left, total: 9))
        XCTAssertNil(layout.destination(from: 8, direction: .down, total: 9))
        XCTAssertNil(layout.destination(from: 2, direction: .up, total: 9))
        XCTAssertNil(layout.destination(from: 0, direction: .down, total: 0))
    }

    func testFiltersIntersectTheSameTypedItemsShownAndExcludeHiddenRemovals() {
        let items = [movie, show, movie]
        let index = LibraryPlaybackIndex(entries: [progress(movie)], remoteWatched: [show.displayKey])
        XCTAssertEqual(index.filtered(items, quick: .all), [movie, show])
        XCTAssertEqual(index.filtered(items, quick: .movies), [movie])
        XCTAssertEqual(index.filtered(items, quick: .series), [show])
        XCTAssertEqual(index.filtered(items, quick: .progress), [movie])
        XCTAssertEqual(index.filtered(items, quick: .watched), [show])
        XCTAssertEqual(index.filtered(items, quick: .all, hidden: [movie.displayKey]), [show])
        let byList = LibraryFilters(query: "DUNE", genre: "Science Fiction", year: "2024", watched: false, listID: "saved")
        XCTAssertEqual(index.filtered(items, quick: .all, filters: byList), [movie])
        XCTAssertTrue(index.filtered(items, quick: .all, type: "series", filters: byList).isEmpty)
    }

    func testMovieProgressUsesRealTimeAndRemoteProgressNeedsNoDuration() {
        let index = LibraryPlaybackIndex(entries: [progress(movie)])
        XCTAssertEqual(index.caption(for: movie.mediaItem, metadata: nil, saved: true), "43% · 1h 35m")
        var entry = progress(movie, minutes: 0, duration: 0)
        entry.remoteProgressPercent = 23
        let remote = LibraryPlaybackIndex(entries: [entry])
        XCTAssertEqual(remote.caption(for: movie.mediaItem, metadata: nil, saved: false), "23%")
        let other = Fastio.LibraryItem(id: movie.id, type: "series", name: "Different title")
        XCTAssertNil(index.resume(other.mediaItem))
        XCTAssertEqual(index.caption(for: other.mediaItem, metadata: nil, saved: true), "Watchlist")
    }

    func testIncompleteEpisodeWinsOverPriorCompletedEpisodesAndRecognisesTVAlias() {
        var completed = progress(show, minutes: 43, duration: 43)
        completed.id = "episode-1"
        completed.season = 1
        completed.episode = 1
        var partial = progress(show, minutes: 32, duration: 46)
        partial.id = "episode-2"
        partial.mediaType = "tv"
        partial.season = 1
        partial.episode = 2
        let index = LibraryPlaybackIndex(entries: [completed, partial])
        XCTAssertEqual(index.resume(show.mediaItem)?.id, partial.id)
        XCTAssertEqual(index.caption(for: show.mediaItem, metadata: nil, saved: true), "S1 E2 · 14m left")
        XCTAssertFalse(index.isWatched(show))
        XCTAssertEqual(index.filtered([show], quick: .progress), [show])
        let marked = LibraryPlaybackIndex(entries: [completed, partial], overrides: [show.displayKey: true])
        XCTAssertNil(marked.resume(show.mediaItem))
        XCTAssertEqual(marked.caption(for: show.mediaItem, metadata: nil, saved: true), "Watched")
    }

    func testNextEpisodeComesOnlyFromExistingMetadataAndUsesTheReleaseDay() {
        var entry = progress(show, minutes: 60, duration: 60)
        entry.season = 2
        entry.episode = 5
        var metadata = show.mediaItem
        metadata.videos = [
            Video(id: "s2e6", season: 2, episode: 6, released: "2025-02-21"),
            Video(id: "s2e5", season: 2, episode: 5, released: "2025-02-14")
        ]
        let index = LibraryPlaybackIndex(entries: [entry])
        XCTAssertEqual(index.caption(for: show.mediaItem, metadata: nil, saved: true), "Watched")
        XCTAssertEqual(index.caption(for: show.mediaItem, metadata: metadata, saved: true,
                                     now: Date(timeIntervalSince1970: 1_800_000_000)), "S2 E6 next")
        XCTAssertTrue(index.caption(for: show.mediaItem, metadata: metadata, saved: true,
                                    now: Date(timeIntervalSince1970: 1_700_000_000)).hasPrefix("Airs "))
    }

    func testRewatchingAnEarlierEpisodeDoesNotOfferAnAlreadyFinishedOne() {
        var first = progress(show, minutes: 46, duration: 46)
        first.season = 1
        first.episode = 1
        var next = first
        next.episode = 2
        next.updatedAt = first.updatedAt.addingTimeInterval(-600)
        var metadata = show.mediaItem
        metadata.videos = [
            Video(id: "s1e1", season: 1, episode: 1),
            Video(id: "s1e2", season: 1, episode: 2)
        ]
        let index = LibraryPlaybackIndex(entries: [first, next])
        XCTAssertEqual(index.caption(for: show.mediaItem, metadata: metadata, saved: true), "Watched")
    }

    func testProgressDoesNotDisappearAfterTwentyTitlesOrReturnAfterDismissal() {
        let movies = (0..<34).map { Fastio.LibraryItem(id: "tt\($0)", type: "movie", name: "Title \($0)") }
        let entries = movies.map { progress($0) }
        var preferences = HomePreferences()
        preferences.dismissedEntries[entries[0].id] = entries[0].updatedAt
        let index = LibraryPlaybackIndex(entries: entries, preferences: preferences)
        XCTAssertEqual(index.filtered(movies, quick: .progress), Array(movies.dropFirst()))
        XCTAssertNil(index.resume(movies[0].mediaItem))
    }
}
