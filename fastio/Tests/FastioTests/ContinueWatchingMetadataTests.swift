import XCTest
@testable import Fastio

@MainActor
final class ContinueWatchingMetadataTests: XCTestCase {
    private func entry(title: String, poster: String? = nil,
                       itemID: String = "tt2298990") -> WatchHistoryEntry {
        WatchHistoryEntry(
            id: itemID, itemID: itemID, mediaType: MediaType.movie.rawValue,
            title: title, poster: poster, positionSeconds: 60, durationSeconds: 600)
    }

    func testBareIMDbIdAndMissingPosterNeedMetadata() {
        XCTAssertTrue(ContinueWatchingMetadata.looksLikeBareID("tt2298990"))
        XCTAssertTrue(ContinueWatchingMetadata.looksLikeBareID(" tt1214961 "))
        XCTAssertFalse(ContinueWatchingMetadata.looksLikeBareID("Interstellar"))
        XCTAssertTrue(ContinueWatchingMetadata.needsMetadata(entry(title: "tt2298990")))
        XCTAssertTrue(ContinueWatchingMetadata.needsMetadata(entry(title: "Interstellar")))
        // A poster alone is not enough: Keep watching cards need 16:9 art.
        var posterOnly = entry(title: "Interstellar", poster: "https://example.invalid/poster.jpg")
        XCTAssertTrue(ContinueWatchingMetadata.needsMetadata(posterOnly))
        posterOnly.background = "https://example.invalid/backdrop.jpg"
        XCTAssertFalse(ContinueWatchingMetadata.needsMetadata(posterOnly))
    }

    func testAddonMetaReplacesTheBareId() {
        var meta = MediaItem(id: "tt2298990", type: .movie, name: "Interstellar",
                             poster: "https://example.invalid/interstellar.jpg")
        meta.background = "https://example.invalid/interstellar-backdrop.jpg"
        let patched = ContinueWatchingMetadata.patched(entry(title: "tt2298990"), with: meta)
        XCTAssertEqual(patched.title, "Interstellar")
        XCTAssertEqual(patched.poster, "https://example.invalid/interstellar.jpg")
        XCTAssertFalse(ContinueWatchingMetadata.needsMetadata(patched))
    }

    func testEpisodeRowsAskForSeriesMeta() {
        var row = entry(title: "tt2298990")
        row.mediaType = MediaType.series.rawValue
        row.season = 1
        row.episode = 2
        XCTAssertEqual(ContinueWatchingMetadata.metaType(for: row), "series")
        XCTAssertEqual(ContinueWatchingMetadata.metaType(for: entry(title: "Film")), "movie")
    }

    func testOldHistoryJSONWithoutBackdropOrStillStillDecodes() throws {
        let json = """
        {"id":"tt1","itemID":"tt1","mediaType":"movie","title":"Interstellar",
         "poster":"https://example.invalid/p.jpg","positionSeconds":60,
         "durationSeconds":600,"watched":false}
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(WatchHistoryEntry.self, from: json)
        XCTAssertEqual(decoded.title, "Interstellar")
        XCTAssertEqual(decoded.poster, "https://example.invalid/p.jpg")
        XCTAssertNil(decoded.background)
        XCTAssertNil(decoded.still)
    }

    func testEnrichPatchesBackdropAndEpisodeStill() {
        var row = entry(title: "tt1")
        row.mediaType = MediaType.series.rawValue
        row.season = 1
        row.episode = 2
        let meta = MediaItem(
            id: "tt1", type: .series, name: "Show",
            poster: "https://example.invalid/poster.jpg",
            background: "https://example.invalid/backdrop.jpg",
            videos: [Video(id: "tt1:1:1", season: 1, episode: 1,
                           thumbnail: "https://example.invalid/e1.jpg"),
                     Video(id: "tt1:1:2", season: 1, episode: 2,
                           thumbnail: "https://example.invalid/e2.jpg")])

        let patched = ContinueWatchingMetadata.patched(row, with: meta)

        XCTAssertEqual(patched.title, "Show")
        XCTAssertEqual(patched.background, "https://example.invalid/backdrop.jpg")
        XCTAssertEqual(patched.still, "https://example.invalid/e2.jpg")
    }

    private typealias Art = ContinueWatchingArtwork

    func testCardArtPrefersStillThenBackdropThenPoster() {
        var row = entry(title: "Show", poster: "poster")
        row.mediaType = MediaType.series.rawValue
        row.season = 1
        row.episode = 2
        row.background = "backdrop"
        row.still = "still"
        XCTAssertEqual(Art.sources(for: row), [
            .init(url: "still", isLandscape: true), .init(url: "backdrop", isLandscape: true),
            .init(url: "poster", isLandscape: false)])

        row.still = nil
        XCTAssertEqual(Art.sources(for: row, thumbnail: "thumb").first, .init(url: "thumb", isLandscape: true))
        XCTAssertEqual(Art.sources(for: row).first, .init(url: "backdrop", isLandscape: true))

        row.background = nil
        XCTAssertEqual(Art.sources(for: row), [.init(url: "poster", isLandscape: false)])

        row = entry(title: "Film", poster: "poster")
        row.background = "backdrop"
        row.still = "still"
        XCTAssertEqual(Art.sources(for: row).first, .init(url: "backdrop", isLandscape: true))
        XCTAssertTrue(Art.sources(for: entry(title: "Bare")).isEmpty)
    }

    func testPosterOnlyRowUsesLoadedMetadataBeforeItsPoster() {
        let row = entry(title: "Film", poster: "poster")
        var meta = MediaItem(id: row.itemID, type: .movie, name: "Film")
        meta.background = "meta-backdrop"
        XCTAssertEqual(Art.sources(for: row, metadata: meta).map(\.url), ["meta-backdrop", "poster"])
    }

    /// The reported card: history kept only a Metahub poster.
    func testMetahubPosterIdentifiesItsBackdrop() {
        let row = entry(title: "You Can See Everything",
                        poster: "https://images.metahub.space/poster/small/tt45368240/img", itemID: "tt45368240")
        XCTAssertEqual(Art.sources(for: row).first,
                       .init(url: "https://images.metahub.space/background/medium/tt45368240/img", isLandscape: true))
        XCTAssertNil(Art.metahubBackdrop(poster: "https://image.tmdb.org/t/p/w500/a.jpg"))
        XCTAssertNil(Art.metahubBackdrop(poster: "https://images.metahub.space/logo/medium/tt1/img"))
        XCTAssertNil(Art.metahubBackdrop(poster: nil))
    }

    func testProgressWritesKeepResolvedArtwork() {
        var saved = entry(title: "Film", poster: "poster")
        saved.background = "backdrop"
        saved.still = "still"
        var sample = entry(title: "Film")
        sample.positionSeconds = 500
        let kept = sample.keepingArtwork(from: saved)
        XCTAssertEqual(kept.poster, "poster")
        XCTAssertEqual(kept.background, "backdrop")
        XCTAssertEqual(kept.still, "still")
        XCTAssertEqual(kept.positionSeconds, 500)

        sample.background = ""
        XCTAssertEqual(sample.keepingArtwork(from: saved).background, "backdrop")
        sample.background = "newer"
        XCTAssertEqual(sample.keepingArtwork(from: saved).background, "newer")
    }

    func testMarkEpisodeWatchedPreservesRuntimeAndRepeatDoesNotReorderHistory() {
        let history = WatchHistory(startsTracking: false)
        history.setSavesSuspended(true)
        let series = MediaItem(id: "show", type: .series, name: "Show")
        history.recordPlayback(itemID: series.id, mediaType: .series, title: "Pilot", poster: nil,
                               position: 30, duration: 1800, season: 1, episode: 1)
        history.setEpisodeWatched(true, item: series, season: 1, episode: 1, title: nil)
        let marked = history.entries.first
        XCTAssertEqual(marked?.durationSeconds, 1800)
        XCTAssertEqual(marked?.positionSeconds, 1800)
        XCTAssertEqual(marked?.title, "Pilot")
        history.setEpisodeWatched(true, item: series, season: 1, episode: 1, title: nil)
        XCTAssertEqual(history.entries.first, marked)
    }

    /// End to end through the store: a player sample and a tracker pull must not
    /// drop art that was already resolved.
    func testStorePreservesArtworkAcrossPlaybackAndRemoteMerge() {
        let history = WatchHistory(startsTracking: false)
        history.setSavesSuspended(true)
        var row = entry(title: "Film", poster: "poster", itemID: "art-test")
        row.background = "backdrop"
        row.updatedAt = Date(timeIntervalSince1970: 1)
        history.replaceEntries([row])

        history.recordPlayback(itemID: "art-test", mediaType: .movie, title: "Film", poster: nil,
                               position: 900, duration: 6000)
        XCTAssertEqual(history.entries.first?.background, "backdrop")
        XCTAssertEqual(history.entries.first?.positionSeconds, 900)

        var remote = entry(title: "Film", itemID: "art-test")
        remote.positionSeconds = 1200
        remote.updatedAt = Date().addingTimeInterval(60)
        history.mergeRemote([remote])
        XCTAssertEqual(history.entries.first?.background, "backdrop")
        XCTAssertEqual(history.entries.first?.positionSeconds, 1200)
    }
}
