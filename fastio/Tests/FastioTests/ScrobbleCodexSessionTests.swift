import XCTest
@testable import Fastio

@MainActor
final class ScrobbleCodexSessionTests: XCTestCase {
    private var film: PlaybackIdentity {
        PlaybackIdentity(itemID: "tt1234567", mediaType: .movie, title: "Fixture", resumeSeconds: 0)
    }

    func testRapidPauseResumeAndBackwardSeekUseOnlyConfirmedPositions() {
        let profile = UUID()
        var now: TimeInterval = 0
        var sent: [PlaybackScrobbleEvent] = []
        var stored: [Double] = []
        let session = PlaybackScrobbleSession(identity: film, profileID: profile, now: { now },
            record: { row, owner in
                XCTAssertEqual(owner, profile)
                stored.append(row.positionSeconds)
            }, send: { sent.append($0) })

        session.observePosition(39)
        session.pauseChanged(true, duration: 200)
        session.flush(duration: 200, isEnded: false)
        XCTAssertTrue(sent.isEmpty)
        XCTAssertTrue(stored.isEmpty)
        session.ready(position: 40, duration: 200, paused: false)
        session.observePosition(41)
        session.pauseChanged(true, duration: 200)
        session.pauseChanged(true, duration: 200)
        now = 0.1
        session.pauseChanged(false, duration: 200)
        session.beginSeek()
        session.observePosition(100)
        session.ready(position: 98, duration: 200, paused: false)
        session.ready(position: 98, duration: 200, paused: false)
        now = 9
        session.observePosition(107)
        session.progress(duration: 200)
        now = 10.2
        session.progress(duration: 200)
        now = 21
        session.progress(duration: 200) // Stalled clock.
        session.beginSeek()
        session.ready(position: 32, duration: 200, paused: false)
        session.beginSeek()
        session.observePosition(199)
        session.stop(duration: 200, isEnded: true)
        session.stop(duration: 200, isEnded: false)
        session.ready(position: 180, duration: 200, paused: false)

        XCTAssertEqual(sent.map(\.action), [.start, .pause, .start, .start, .start, .start, .stop])
        XCTAssertEqual(sent.map(\.percent), [20, 20.5, 20.5, 49, 53.5, 16, 16])
        XCTAssertEqual(stored, [40, 41, 41, 98, 107, 32, 32])
        XCTAssertFalse(sent.last?.entry.watched ?? true, "An unconfirmed seek to the end cannot complete a title.")
        XCTAssertTrue(sent.allSatisfy { $0.profileID == profile && $0.entry.id == "tt1234567" })
    }

    func testInitiallyPausedEpisodeKeepsSeasonZeroAndDoesNotReportBufferRestarts() throws {
        let identity = PlaybackIdentity(itemID: "tmdb:812", mediaType: .series, title: "A show",
                                        season: 0, episode: 3, resumeSeconds: 20)
        var events: [PlaybackScrobbleEvent] = []
        let session = PlaybackScrobbleSession(identity: identity, profileID: UUID(),
            record: { _, _ in }, send: { events.append($0) })
        session.ready(position: 20, duration: 400, paused: true)
        session.ready(position: 20, duration: 400, paused: true)
        session.progress(duration: 400)
        session.beginSeek()
        session.ready(position: 80, duration: 400, paused: true)
        session.beginSeek()
        session.ready(position: 80, duration: 400, paused: true, reportSeek: false)
        session.pauseChanged(false, duration: 400)
        session.observePosition(401)
        session.stop(duration: 400, isEnded: true)

        XCTAssertEqual(events.map(\.action), [.pause, .pause, .start, .stop])
        XCTAssertEqual(events.map(\.percent), [5, 20, 20, 100])
        let row = try XCTUnwrap(events.last?.entry)
        XCTAssertEqual(row.id, "tmdb:812:0:3")
        XCTAssertTrue(row.watched)
        let media = TrackingMediaReference.from(entry: row)
        XCTAssertEqual(media.kind, .show)
        XCTAssertEqual(media.season, 0)
        XCTAssertEqual(media.episode, 3)
        XCTAssertEqual(media.ids.tmdb, 812)
    }

    func testProfileSwitchRejectsLateLocalWritesAndKeepsRemoteOwner() {
        let launch = UUID(), other = UUID()
        var active = launch
        var stored: [Double] = []
        var sent: [PlaybackScrobbleEvent] = []
        let session = PlaybackScrobbleSession(identity: film, profileID: launch,
            record: { row, profile in
                if PlaybackScrobbleSession.shouldRecord(row, profileID: profile, activeProfileID: active) {
                    stored.append(row.positionSeconds)
                }
            }, send: { sent.append($0) })
        session.ready(position: 0, duration: 240, paused: false)
        session.observePosition(70)
        session.pauseChanged(true, duration: 240)
        active = other
        session.observePosition(90)
        session.pauseChanged(false, duration: 240)
        session.flush(duration: 240, isEnded: false)
        session.stop(duration: 240, isEnded: false)
        XCTAssertEqual(stored, [70])
        XCTAssertEqual(sent.map(\.profileID), [launch, launch, launch, launch])
        XCTAssertEqual(sent.map(\.action), [.start, .pause, .start, .stop])
        XCTAssertEqual(sent.last?.entry.positionSeconds, 90)
    }

    func testInvalidSamplesCannotPoisonAStopAndFlushIsNonterminal() {
        var sent: [PlaybackScrobbleEvent] = []
        var stored: [Double] = []
        let session = PlaybackScrobbleSession(identity: film, profileID: UUID(),
            record: { row, _ in stored.append(row.positionSeconds) }, send: { sent.append($0) })
        session.ready(position: 10, duration: 200, paused: false)
        session.observePosition(50)
        session.observePosition(-1)
        session.observePosition(.infinity)
        session.observePosition(.nan)
        session.flush(duration: .nan, isEnded: false)
        session.pauseChanged(true, duration: 0)
        session.terminate()
        session.terminate()
        XCTAssertEqual(sent.map(\.action), [.start, .pause, .stop])
        XCTAssertEqual(sent.map(\.percent), [5, 25, 25])
        XCTAssertEqual(stored, [10, 50, 50, 50])
    }

    func testNoPlaybackForMissingProfileLiveChannelOrPartialEpisode() {
        var channel = film
        channel.mediaType = .channel
        var partial = film
        partial.mediaType = .series
        partial.season = 2
        var empty = film
        empty.itemID = "  "
        let fixtures: [(PlaybackIdentity, UUID?)] = [(film, nil), (channel, UUID()), (partial, UUID()), (empty, UUID())]
        for (identity, owner) in fixtures {
            let session = PlaybackScrobbleSession(identity: identity, profileID: owner,
                record: { _, _ in XCTFail("Invalid media must not change history") },
                send: { _ in XCTFail("Invalid media must not be sent") })
            session.ready(position: 20, duration: 300, paused: false)
            session.pauseChanged(true, duration: 300)
            session.flush(duration: 300, isEnded: false)
            session.stop(duration: 300, isEnded: false)
        }
    }

    func testStoppingBeforeFirstFrameRejectsLateRestart() {
        let session = PlaybackScrobbleSession(identity: film, profileID: UUID(),
            record: { _, _ in XCTFail("No decoded frame") }, send: { _ in XCTFail("No decoded frame") })
        session.stop(duration: 240, isEnded: false)
        session.ready(position: 70, duration: 240, paused: false)
    }

    func testTokenRefreshKeepsOneLoginWhileAReplacementLoginIsDistinct() throws {
        let initial = TrackerToken(accessToken: "fixture-initial", username: "First", accountID: 12)
        let updated = initial.refreshed(with: TrackerToken(accessToken: "fixture-refresh"))
        let restored = try JSONDecoder().decode(TrackerToken.self, from: JSONEncoder().encode(updated))
        XCTAssertEqual(restored.scrobbleGrant, initial.scrobbleGrant)
        XCTAssertEqual(restored.accountID, 12)
        XCTAssertEqual(restored.username, "First")
        XCTAssertNotEqual(restored.scrobbleGrant, TrackerToken(accessToken: "fixture-other").scrobbleGrant)
        XCTAssertFalse(restored.scrobbleGrant.contains("fixture"))
    }
}
