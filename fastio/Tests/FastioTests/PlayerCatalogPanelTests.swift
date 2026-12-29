import XCTest
@testable import Fastio

final class PlayerCatalogPanelTests: XCTestCase {
    private let session = UUID()
    private let viewer = UUID()
    private var series: PlaybackIdentity {
        PlaybackIdentity(itemID: "series-fixture", mediaType: .series, title: "A Series",
                         season: 1, episode: 2, resumeSeconds: 0)
    }
    private var sample: PlaybackControlSample {
        PlaybackControlSample(sessionID: session, mediaKey: "series|fixture|1|2", position: 70,
                              duration: 120, paused: false, buffering: false, rate: 1, ready: true)
    }

    func testRejectsStaleViewAndSession() throws {
        let route = try XCTUnwrap(PlaybackPanelRoute(menu: .sources, sessionID: session,
                                                    profileID: viewer, identity: series, sample: sample))
        XCTAssertFalse(route.matches(sample, profile: UUID()))
        XCTAssertFalse(route.matches(nil, profile: viewer))
        var other = sample
        other.sessionID = UUID()
        XCTAssertFalse(route.matches(other, profile: viewer))
        other = sample
        other.mediaKey = "different"
        XCTAssertFalse(route.matches(other, profile: viewer))
        other = sample
        other.ready = false
        XCTAssertFalse(route.matches(other, profile: viewer))
        XCTAssertNil(PlaybackPanelRoute(menu: .audio, sessionID: session, profileID: viewer,
                                        identity: series, sample: other))
        XCTAssertNil(PlaybackPanelRoute(menu: .episodes, sessionID: session, profileID: nil,
                                        identity: series, sample: sample))
    }

    func testNeverCarriesCurrentPositionIntoAnotherEpisode() throws {
        let route = try XCTUnwrap(PlaybackPanelRoute(menu: .episodes, sessionID: session, profileID: viewer,
                                                    identity: series, sample: sample))
        var later = sample
        later.position += 7
        let video = Video(id: "video", season: 1, episode: 2)
        XCTAssertEqual(route.position(for: video, sample: later, profile: viewer), 77)
        XCTAssertNil(route.position(for: Video(id: "video", season: 2, episode: 2), sample: later, profile: viewer))
        XCTAssertNil(route.position(for: nil, sample: later, profile: viewer))
        later.position = .nan
        XCTAssertNil(route.position(for: video, sample: later, profile: viewer))
    }

    func testMovieSourcesButNoEpisodeDrawer() throws {
        let film = PlaybackIdentity(itemID: "film", mediaType: .movie, title: "Movie", resumeSeconds: 0)
        XCTAssertNil(PlaybackPanelRoute(menu: .episodes, sessionID: session, profileID: viewer,
                                        identity: film, sample: sample))
        let route = try XCTUnwrap(PlaybackPanelRoute(menu: .sources, sessionID: session,
                                                    profileID: viewer, identity: film, sample: sample))
        XCTAssertEqual(route.position(for: nil, sample: sample, profile: viewer), 70)
    }

    func testEpisodeListStartsAtPlayingRowAndPutsSpecialsLast() {
        let item = MediaItem(id: "series-fixture", type: .series, name: "A Series", videos: [
            Video(id: "three", season: 1, episode: 3), Video(id: "zero", season: 0, episode: 1),
            Video(id: "legacy", episode: 7), Video(id: "b", season: 2, episode: 1),
            Video(id: "two", season: 1, episode: 2), Video(id: "one", season: 1, episode: 1),
            Video(id: "not-an-episode")])
        let index = PlayerEpisodeDirectory(item: item, playing: series, entries: [])
        XCTAssertEqual(index.seasons, [1, 2, 0])
        XCTAssertEqual(index.groups[1]?.map(\.id), ["one", "two", "three"])
        XCTAssertEqual(index.groups[0]?.map(\.id), ["zero", "legacy"])
        XCTAssertEqual(index.current?.id, "two")
        XCTAssertEqual(index.currentIndex, 1)
        XCTAssertEqual(index.initialSeason(0), 0)
        XCTAssertEqual(index.initialSeason(7), 1)
    }

    @MainActor func testDirectTabWinsOnceAndDoesNotChangeSavedDefault() {
        let model = PlayerMenuModel(defaults: nil)
        let payload = #"{"session":1,"kind":"tracks","requestedTab":"audio","origin":[0,0,1,1],"right":1,"bottom":1,"subs":[],"audio":[],"speeds":[],"scale":1,"boxed":false,"delay":0}"#
        model.receive(payload)
        XCTAssertEqual(model.tab, .audio)
        model.receive(payload.replacingOccurrences(of: #""requestedTab":"audio""#, with: #""requestedTab":"sub""#))
        XCTAssertEqual(model.tab, .audio)
        model.receive("")
        model.receive(payload.replacingOccurrences(of: #""session":1"#, with: #""session":2"#)
            .replacingOccurrences(of: #""requestedTab":"audio","#, with: ""))
        XCTAssertEqual(model.tab, .sub)
    }
}
