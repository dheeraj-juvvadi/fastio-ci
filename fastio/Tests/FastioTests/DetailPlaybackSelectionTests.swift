import XCTest
@testable import Fastio

final class DetailPlaybackSelectionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_795_400_000)

    private func video(_ season: Int, _ episode: Int, released: String? = nil) -> Video {
        Video(id: "tt-detail:\(season):\(episode)", season: season, episode: episode, released: released)
    }

    private func item(_ videos: [Video], type: MediaType = .series) -> MediaItem {
        MediaItem(id: "tt-detail", type: type, name: "Detail fixture", videos: videos)
    }

    private func row(_ season: Int? = nil, _ episode: Int? = nil, progress: Double = 0,
                     watched: Bool = false, updated: Double = 1, type: String = "series") -> WatchHistoryEntry {
        WatchHistoryEntry(id: "tt-detail:\(season ?? -1):\(episode ?? -1)", itemID: "tt-detail",
                          mediaType: type, title: "Fixture", positionSeconds: progress * 2400,
                          durationSeconds: 2400, updatedAt: Date(timeIntervalSince1970: updated),
                          season: season, episode: episode, watched: watched)
    }

    private func selection(_ videos: [Video], _ rows: [WatchHistoryEntry], preferFurthest: Bool = true) -> DetailPlaybackSelection {
        DetailPlaybackSelection.resolve(item: item(videos), groups: DetailFormatting.groupedEpisodes(videos),
                                        entries: rows, preferFurthest: preferFurthest, now: now)
    }

    func testScrollSnapshotKeepsSeasonAndHeroInSyncAfterAHistoryChange() throws {
        let videos = [video(1, 1, released: "2020-01-01"), video(1, 2, released: "2020-02-02"),
                      video(2, 1, released: "2099-01-01T12:00:00Z")]
        let series = item(videos)
        let groups = DetailFormatting.groupedEpisodes(videos)
        var rows = [row(1, 1, watched: true), row(1, 2, progress: 0.5)]
        var view = DetailEpisodeSnapshot(item: series, groups: groups, entries: rows, preferFurthest: true, now: now)
        XCTAssertEqual(view.selection.video?.id, videos[1].id)
        XCTAssertEqual(view.nextUpBySeason[1]?.id, videos[1].id)
        XCTAssertEqual(view.seasons[2]?.count, 0)
        XCTAssertNotNil(view.nextRelease)
        rows.append(row(1, 2, watched: true, updated: 5))
        view = DetailEpisodeSnapshot(item: series, groups: groups, entries: rows, preferFurthest: true, now: now)
        XCTAssertTrue(view.regularWatched)
        XCTAssertEqual(view.watchedSeasons, [1])
        XCTAssertNil(view.nextUpBySeason[1])
        XCTAssertTrue(view.isWatched(videos[1]))
    }

    func testRepeatedEpisodeRenderingUsesPreparedValuesForLongSeries() {
        let videos = (1...1024).map { video(1, $0, released: "2020-01-01") }
        let groups = DetailFormatting.groupedEpisodes(videos)
        let rows = [row(1, 800, progress: 0.5)]
        let view = DetailEpisodeSnapshot(item: item(videos), groups: groups, entries: rows, preferFurthest: true, now: now)
        for _ in 0..<120 {
            XCTAssertEqual(view.selection.video?.episode, 800)
            XCTAssertEqual(view.nextUpBySeason[1]?.episode, 800)
            XCTAssertEqual(view.seasons[1]?.count, 1024)
        }
        XCTAssertNotNil(homeReleaseDate("2023"))
        XCTAssertNil(homeReleaseDate("unknown"))
    }

    func testNewSeriesStartsWithRegularSeasonInsteadOfSpecials() {
        let videos = [video(0, 1), video(2, 1), video(1, 1)]
        let result = selection(videos, [])
        XCTAssertEqual(result.video?.id, video(1, 1).id)
        XCTAssertNil(result.resumeEntry)
        XCTAssertEqual(DetailEpisodeState.initialSeason(groups: DetailFormatting.groupedEpisodes(videos),
                                                        preferredVideo: result.video), 1)
    }

    func testResumeSelectsMatchingEpisodeAndSeasonFromUnsortedHistory() {
        let videos = [video(1, 1), video(2, 1)]
        let result = selection(videos, [row(1, 1, watched: true), row(2, 1, progress: 0.4, updated: 2)])
        XCTAssertEqual(result.video?.id, video(2, 1).id)
        XCTAssertEqual(result.resumeEntry?.progress, 0.4)
        XCTAssertEqual(DetailEpisodeState.initialSeason(groups: DetailFormatting.groupedEpisodes(videos),
                                                        preferredVideo: result.video), 2)
    }

    func testNinetyPercentCompletionAdvancesAcrossSeasonWithoutResume() {
        let result = selection([video(1, 1), video(2, 1)], [row(1, 1, progress: 0.91)])
        XCTAssertEqual(result.video?.id, video(2, 1).id)
        XCTAssertNil(result.resumeEntry)
        XCTAssertTrue(result.isUpNext)
    }

    func testExplicitWatchedMarkWithNoRealDurationNeverResumes() {
        var watched = row(1, 1, watched: true)
        watched.positionSeconds = 1
        watched.durationSeconds = 1
        let result = selection([video(1, 1), video(1, 2)], [watched])
        XCTAssertEqual(result.video?.episode, 2)
        XCTAssertNil(result.resumeEntry)
    }

    func testLaterCompletionDoesNotResumeOlderPartialEpisode() {
        let result = selection([video(1, 1), video(1, 2), video(1, 3)],
                               [row(1, 1, progress: 0.4), row(1, 2, watched: true, updated: 2)])
        XCTAssertEqual(result.video?.episode, 3)
        XCTAssertNil(result.resumeEntry)
    }

    func testFurthestEpisodePreferenceAndRecentEpisodePreference() {
        let videos = (1...4).map { video(1, $0) }
        let rows = [row(1, 3, watched: true, updated: 1), row(1, 1, watched: true, updated: 2)]
        XCTAssertEqual(selection(videos, rows).video?.episode, 4)
        XCTAssertEqual(selection(videos, rows, preferFurthest: false).video?.episode, 2)
    }

    func testFutureEpisodeIsNotPrimaryOrBulkWatchedCandidate() {
        let videos = [video(1, 1), video(2, 1, released: "2099-01-01T12:00:00Z")]
        let result = selection(videos, [row(1, 1, watched: true)])
        XCTAssertEqual(result.video?.id, videos[0].id) // Rewatch, not an unavailable next episode.
        XCTAssertFalse(result.isUpNext)
        XCTAssertEqual(DetailEpisodeState.released(videos, now: now).map(\.id), [videos[0].id])
    }

    func testFutureOnlyAndEmptySeriesHaveNoPlaybackTarget() {
        XCTAssertNil(selection([video(1, 1, released: "2099-01-01")], []).video)
        XCTAssertNil(selection([], [row(1, 1, progress: 0.5)]).video)
    }

    func testUnknownReleaseDateAndSpecialsOnlySeriesRemainPlayable() {
        XCTAssertEqual(selection([video(0, 1)], []).video?.season, 0)
        XCTAssertEqual(selection([video(1, 1, released: "unknown")], []).video?.episode, 1)
    }

    func testMissingHistoryEpisodeDoesNotMismatchHeroAndSource() {
        let result = selection([video(1, 1)], [row(3, 7, progress: 0.5)])
        XCTAssertEqual(result.video?.episode, 1)
        XCTAssertNil(result.resumeEntry)
    }

    func testFinishedMovieDoesNotOfferResumeButPartialMovieDoes() {
        let movie = item([], type: .movie)
        let completed = DetailPlaybackSelection.resolve(item: movie, groups: [],
                                                        entries: [row(progress: 0.91, type: "movie")])
        XCTAssertNil(completed.resumeEntry)
        let partial = DetailPlaybackSelection.resolve(item: movie, groups: [],
                                                      entries: [row(progress: 0.4, type: "movie")])
        XCTAssertEqual(partial.resumeEntry?.progress, 0.4)
    }

    func testSameIDFromDifferentMediaTypeCannotHijackSelectionOrWatchedState() {
        let videos = [video(1, 1), video(1, 2)]
        let rows = [row(1, 1, progress: 0.5, type: "movie")]
        XCTAssertNil(selection(videos, rows).resumeEntry)
        XCTAssertFalse(DetailEpisodeState.isWatched(videos[0], item: item(videos),
                                                   entries: [row(1, 1, watched: true, type: "movie")]))
        XCTAssertNotNil(selection(videos, [row(1, 1, progress: 0.4, type: "tv")]).resumeEntry)
    }

    func testWatchedStateUsesRemoteProgressAndRejectsShortPlaceholderCompletion() {
        let episode = video(1, 1)
        var remote = row(1, 1)
        remote.durationSeconds = 0
        remote.remoteProgressPercent = 91
        XCTAssertTrue(DetailEpisodeState.isWatched(episode, item: item([episode]), entries: [remote]))
        var placeholder = row(1, 1)
        placeholder.durationSeconds = 20
        placeholder.positionSeconds = 20
        XCTAssertFalse(DetailEpisodeState.isWatched(episode, item: item([episode]), entries: [placeholder]))
    }

    func testInitialSeasonFallsBackWhenPreferredEpisodeIsMissing() {
        let groups = DetailFormatting.groupedEpisodes([video(0, 1), video(3, 1), video(1, 1)])
        XCTAssertEqual(DetailEpisodeState.initialSeason(groups: groups, preferredVideo: video(8, 1)), 1)
        XCTAssertNil(DetailEpisodeState.initialSeason(groups: [], preferredVideo: nil))
    }
}
