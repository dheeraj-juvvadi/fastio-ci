import Foundation
import XCTest
@testable import Fastio

final class DetailsCodexPresentationTests: XCTestCase {
    private let movie = MediaItem(id: "tt15239678", type: .movie, name: "Dune: Part Two", year: 2024)

    func testCatalogBackdropStaysPutThroughMetadataAndLocalization() throws {
        let url = try XCTUnwrap(URL(string: "https://example.invalid/catalog.jpg"))
        var choice = DetailArtworkChoice()
        XCTAssertEqual(choice.candidate(remembered: nil, catalog: url.absoluteString, metadata: nil, localized: nil,
                                        poster: "https://example.invalid/poster.jpg", allowPoster: false), url)
        choice.displayed = url
        XCTAssertEqual(choice.candidate(remembered: nil, catalog: nil, metadata: "https://example.invalid/other.jpg",
                                        localized: "https://example.invalid/local.jpg", poster: nil,
                                        allowPoster: true), url)
    }

    func testFailedArtIsSkippedAndPortraitWaitsForWideOptions() throws {
        let broken = try XCTUnwrap(URL(string: "https://example.invalid/unavailable.jpg"))
        let valid = try XCTUnwrap(URL(string: "https://example.invalid/valid.jpg"))
        let poster = "https://example.invalid/portrait.jpg"
        var choice = DetailArtworkChoice()
        choice.failed.insert(broken)
        XCTAssertNil(choice.candidate(remembered: broken, catalog: "  ", metadata: "not a URL", localized: nil,
                                      poster: poster, allowPoster: false))
        XCTAssertNil(choice.candidate(remembered: broken, catalog: broken.absoluteString, metadata: nil,
                                      localized: nil, poster: poster, allowPoster: false))
        XCTAssertEqual(choice.candidate(remembered: broken, catalog: broken.absoluteString, metadata: nil,
                                        localized: valid.absoluteString, poster: poster, allowPoster: true), valid)
        XCTAssertEqual(choice.candidate(remembered: nil, catalog: broken.absoluteString, metadata: nil, localized: nil,
                                        poster: poster, allowPoster: true)?.absoluteString, poster)
        XCTAssertNil(DetailArtworkChoice.url("data:text/plain,invalid"))
        XCTAssertNil(DetailArtworkChoice.url("file_name.jpg"))
    }

    func testRevisitRemembersOnlySuccessfulURLsByTitleTypeAndProfile() throws {
        let profile = UUID()
        let key = DetailArtworkKey(movie, profile: profile)
        let other = DetailArtworkKey(movie, profile: UUID())
        let series = DetailArtworkKey(MediaItem(id: movie.id, type: .series, name: movie.name), profile: profile)
        let url = try XCTUnwrap(URL(string: "https://example.invalid/remembered.jpg"))
        var history = DetailArtworkHistory(capacity: 2)
        history.remember(url, for: key)
        XCTAssertEqual(DetailArtworkChoice().candidate(remembered: history[key], catalog: "https://example.invalid/different.jpg",
                                                       metadata: nil, localized: nil, poster: nil, allowPoster: false), url)
        XCTAssertNil(history[other])
        XCTAssertNil(history[series])
        history.remember(url, for: other)
        history.remember(url, for: series)
        XCTAssertNil(history[key])
        XCTAssertEqual(history[other], url)
        XCTAssertEqual(history[series], url)
    }

    func testDockAndControlWidthsAtSourceProbeSizes() {
        for (width, picker) in [(1340.0, 464.0), (1180.0, 400.0), (924.0, 352.0), (900.0, 352.0), (876.0, 352.0), (874.0, 352.0)] {
            let size = CGSize(width: width, height: 860)
            let open = DetailLayout(viewport: size, series: false, reservePanel: true)
            let closed = DetailLayout(viewport: size, series: false, reservePanel: false)
            XCTAssertTrue(open.docksPanel)
            XCTAssertEqual(open.panelSpace, CGFloat(picker + 16))
            XCTAssertGreaterThanOrEqual(open.copyWidth, 256 + 12 + 184)
            XCTAssertEqual(open.copyWidth + open.leading + open.trailing + open.panelSpace, CGFloat(width))
            XCTAssertEqual(closed.copyWidth - open.copyWidth, open.panelSpace)
            XCTAssertEqual(closed.heroHeight, open.heroHeight)
        }
        let compact = DetailLayout(viewport: CGSize(width: 390, height: 844), series: true, reservePanel: true)
        XCTAssertFalse(compact.docksPanel)
        XCTAssertEqual(compact.panelSpace, 0)
        XCTAssertLessThanOrEqual(DetailLayout.pickerWidth(in: 390) + 32, 390)
        XCTAssertGreaterThanOrEqual(compact.copyWidth, 256)
    }

    func testSectionVisibilityAndCustomOrderSurviveContinuousFlow() {
        var settings = MetaScreenSettings()
        XCTAssertEqual(settings.detailFlow(series: false), [.cast, .details, .trailers, .collection, .moreLikeThis, .comments])
        XCTAssertEqual(settings.detailFlow(series: true).first, .episodes)
        settings.setEnabled(false, for: .details)
        XCTAssertTrue(settings.detailFlow(series: true).contains(.details), "Production still provides About")
        settings.setEnabled(false, for: .production)
        XCTAssertFalse(settings.detailFlow(series: true).contains(.details))
        settings.setEnabled(false, for: .episodes)
        XCTAssertFalse(settings.detailFlow(series: true).contains(.episodes))
        settings.sections = [.init(.trailers), .init(.cast), .init(.overview), .init(.moreLikeThis)]
        XCTAssertEqual(settings.detailFlow(series: false), [.trailers, .cast, .moreLikeThis])
    }

    func testEpisodeDataKeepsRegularCountsAndSelectsTheRealProviderID() {
        let special = Video(id: "special", season: 0, episode: 1)
        let first = Video(id: "first", season: 1, episode: 1)
        let next = Video(id: "provider-episode", season: 2, episode: 1)
        let future = Video(id: "future", season: 2, episode: 2, released: "2030-01-01")
        let title = MediaItem(id: "tt0903747", type: .series, name: "Breaking Bad", videos: [future, next, special, first])
        let row = WatchHistoryEntry(id: "tt0903747:1:1", itemID: title.id, mediaType: "series", title: title.name,
                                    season: 1, episode: 1, watched: true)
        let data = DetailEpisodeData(item: title, history: [row], preferFurthest: false,
                                     now: Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(data.seasonCount, 2)
        XCTAssertEqual(data.episodeCount, 3)
        XCTAssertEqual(data.group(2)?.episodes.map(\.id), [next.id, future.id])
        XCTAssertNil(data.group(4))
        XCTAssertEqual(data.earliestUnwatchedSeason, 2)
        XCTAssertEqual(data.snapshot.selection.video?.id, next.id)
        XCTAssertEqual(data.snapshot.seasons[2], [next])
        XCTAssertNotNil(data.snapshot.nextRelease)
    }

    func testSplitControlIgnoresStatusFromAnotherTitleEpisodeOrProfile() {
        let series = MediaItem(id: "tt0903747", type: .series, name: "Breaking Bad")
        let profile = UUID()
        let first = Video(id: "episode", season: 1, episode: 1)
        let second = Video(id: "episode", season: 1, episode: 2)
        let target = DetailSourceTarget(item: series, video: first, profile: profile)
        let status = DetailSourceStatus(target: target, playable: true, checking: false)
        for mismatch in [DetailSourceTarget(item: series, video: second, profile: profile),
                         DetailSourceTarget(item: series, video: first, profile: UUID()),
                         DetailSourceTarget(item: movie, video: first, profile: profile)] {
            let split = DetailSplitSource.resolve(target: mismatch, status: status, selectedMarks: nil,
                                                  lookupPending: false, hasTarget: true, metadataReady: true,
                                                  discoveryEnabled: true)
            XCTAssertFalse(split.hasPlayableSource)
            XCTAssertTrue(split.isChecking)
            XCTAssertTrue(split.marks.isEmpty)
        }
    }

    func testSelectedFileCanBeUnmarkedAndDiscoveryNeverInventsMarks() {
        let target = DetailSourceTarget(item: movie, video: nil, profile: nil)
        let empty = DetailSourceStatus(target: target, playable: false, checking: false)
        let disabled = DetailSplitSource.resolve(target: target, status: empty, selectedMarks: nil,
                                                 lookupPending: false, hasTarget: true, metadataReady: true,
                                                 discoveryEnabled: true)
        XCTAssertFalse(disabled.canPlay(hasTarget: true, isStarting: false))
        XCTAssertFalse(disabled.isChecking)
        let unmarked = DetailSplitSource.resolve(target: target, status: empty, selectedMarks: [],
                                                 lookupPending: false, hasTarget: true, metadataReady: true,
                                                 discoveryEnabled: true)
        XCTAssertTrue(unmarked.canPlay(hasTarget: true, isStarting: false))
        XCTAssertTrue(unmarked.marks.isEmpty)
        let waiting = DetailSplitSource.resolve(target: target, status: nil, selectedMarks: [.resolution("4K"), .remux],
                                                lookupPending: false, hasTarget: true, metadataReady: true,
                                                discoveryEnabled: true)
        XCTAssertTrue(waiting.hasPlayableSource)
        XCTAssertEqual(waiting.marks, [.resolution("4K"), .remux])
    }

    @MainActor func testMetadataFailureAndRetryPreserveCatalogAndIncrementOnlyEpisodeRevision() async {
        let title = MediaItem(id: "tt0903747", type: .series, name: "Breaking Bad", background: "https://example.invalid/wide.jpg")
        let loader = MetaDetailLoader(item: title)
        let profile = UUID()
        await loader.load(profileID: profile, currentProfileID: { profile }, requests: [])
        XCTAssertEqual(loader.item, title)
        XCTAssertEqual(loader.episodeRevision, 0)
        var update = title
        update.name = title.id
        update.background = nil
        update.videos = [Video(id: "tt0903747:1:1")]
        let loaded = update
        await loader.load(profileID: profile, currentProfileID: { profile }, requests: [{ loaded }], force: true)
        XCTAssertEqual(loader.item.name, title.name)
        XCTAssertEqual(loader.item.background, title.background)
        XCTAssertEqual(loader.episodeRevision, 1)
        await loader.load(profileID: profile, currentProfileID: { profile }, requests: [{ loaded }], force: true)
        XCTAssertEqual(loader.episodeRevision, 1)
        XCTAssertNil(loader.errorMessage)
    }

    func testKeepWatchingResolvesTheProviderEpisodeWithoutChangingStartOver() {
        let actual = Video(id: "provider-special-id", title: "Pilot", season: 1, episode: 1)
        let series = MediaItem(id: "tt0903747", type: .series, name: "Breaking Bad", videos: [actual])
        let data = DetailEpisodeData(item: series, history: [], preferFurthest: true)
        let request = DetailSourceRequest(video: Video(id: "tt0903747:1:1"), startOver: true)
        XCTAssertEqual(request.resolvedVideo(in: data), actual)
        XCTAssertTrue(request.startOver)
        let missing = DetailSourceRequest(video: Video(id: "tt0903747:2:1"), startOver: false)
        XCTAssertEqual(missing.resolvedVideo(in: data)?.id, "tt0903747:2:1")
        XCTAssertNil(DetailSourceRequest(video: nil, startOver: false).resolvedVideo(in: data))
    }

    func testEpisodeSummaryUsesRealDurationsExcludesFutureAndFindsLocalizedTitle() {
        let pilot = Video(id: "tt0903747:1:1", title: "Pilot")
        let next = Video(id: "tt0903747:1:2")
        let future = Video(id: "tt0903747:1:3", released: "2030-01-01")
        let videos = [pilot, next, future]
        let title = MediaItem(id: "tt0903747", type: .series, name: "Breaking Bad", videos: videos)
        let partial = WatchHistoryEntry(id: pilot.id, itemID: title.id, mediaType: "series", title: title.name,
                                        positionSeconds: 600, durationSeconds: 3600, season: 1, episode: 1)
        let data = DetailEpisodeData(item: title, history: [partial], preferFurthest: true,
                                     now: Date(timeIntervalSince1970: 1_700_000_000))
        let incomplete = DetailSeasonSummary(videos: videos, season: 1, snapshot: data.snapshot, localized: [:], query: "")
        XCTAssertNil(incomplete.remainingMinutes)
        let local = TMDBSeasonEpisodes.Episode(episodeNumber: 2, name: "Cat's in the Bag...", overview: nil, stillPath: nil, runtime: 48)
        let result = DetailSeasonSummary(videos: videos, season: 1, snapshot: data.snapshot, localized: [2: local], query: "bag")
        XCTAssertEqual(result.matches.map(\.id), [next.id])
        XCTAssertEqual(result.runtimes, [next.id: 2_880])
        XCTAssertEqual(result.remainingMinutes, 98)
    }

    func testPreviousAndWatchedPrefixStayAlignedForGaps() {
        let videos = (1...5).map { Video(id: "tt0903747:1:\($0)") }
        let item = MediaItem(id: "tt0903747", type: .series, name: "Breaking Bad", videos: videos)
        let history = [1, 2, 4].map { (episode: Int) in
            WatchHistoryEntry(id: "tt0903747:1:\(episode)", itemID: item.id, mediaType: "series", title: item.name,
                              season: 1, episode: episode, watched: true)
        }
        let snapshot = DetailEpisodeData(item: item, history: history, preferFurthest: true).snapshot
        XCTAssertEqual(snapshot.watchedCounts[1], 3)
        XCTAssertEqual(snapshot.watchedPrefixes[1], 2)
        XCTAssertEqual(snapshot.firstUnwatchedIndex, 2)
        XCTAssertEqual(snapshot.previousReleasedCounts[videos[0].id], 0)
        XCTAssertEqual(snapshot.previousReleasedCounts[videos[4].id], 4)
        XCTAssertEqual(snapshot.episodePositions[videos[4].id], 4)
    }

    @MainActor func testReturningBeforeCancelledProviderUnwindsCannotLoseTheReplacementResult() async {
        let seed = MediaItem(id: "tt0903747", type: .series, name: "Breaking Bad")
        let loader = MetaDetailLoader(item: seed)
        let profile = UUID()
        let old = MediaItem(id: seed.id, type: .series, name: "Old response")
        let replacement = MediaItem(id: seed.id, type: .series, name: seed.name, videos: [Video(id: "tt0903747:1:1")])
        await loader.load(profileID: profile, currentProfileID: { profile }, requests: [{
            loader.cancelPending()
            await loader.load(profileID: profile, currentProfileID: { profile }, requests: [{ replacement }])
            return old
        }])
        XCTAssertEqual(loader.item, replacement)
        XCTAssertFalse(loader.isLoading)
        XCTAssertNil(loader.errorMessage)
        XCTAssertEqual(loader.episodeRevision, 1)
    }
}
