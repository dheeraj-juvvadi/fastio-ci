import XCTest
@testable import Fastio

/// "Are you still watching?" (NuvioDesktop 0.1.44 `PlayerStillWatching.kt`) and
/// the subtitle drop shadow / ASS opt-in mapping (`toMpvSubtitleShadow`).
@MainActor
final class StillWatchingTests: XCTestCase {
    var folder: URL!
    var profile: Profile!
    var identity: PlaybackIdentity!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("still-watching-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        StoreLocation.overrideDirectory = folder
        ResponseCache.diskDirectoryOverride = folder
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        HTTP.sessionOverride = URLSession(configuration: config)
        profile = Profile(name: "Fixture", avatarEmoji: "F", avatarColorHex: "#123456")
        let addon = InstalledAddon(name: "Fixture", manifestURL: "https://\(UUID()).invalid/manifest.json")
        Settings.shared.profiles = [profile]
        Settings.shared.perProfile = [profile.id.uuidString: ProfileData(addons: [addon])]
        Settings.shared.activateProfile(id: profile.id)
        Settings.shared.playback = PlaybackSettings()
        Settings.shared.streamSelection = StreamSelectionSettings()
        let episodes = [Video(id: "one", title: "First", season: 1, episode: 1),
                        Video(id: "two", title: "Second", season: 1, episode: 2)]
        let item = MediaItem(id: "series-still", type: .series, name: "Series", videos: episodes)
        let plan = NextEpisodePlan.make(videos: episodes, matchingID: "one", season: 1, episode: 1, item: item,
                                        manifests: [addon.manifestURL])
        identity = PlaybackIdentity(itemID: item.id, mediaType: .series, title: item.name, season: 1, episode: 1,
                                    resumeSeconds: 0, nextEpisode: plan, durationSeconds: 2400)
        StubURLProtocol.install { _ in .init(body: Data(#"{"streams":[]}"#.utf8)) }
    }

    override func tearDown() async throws {
        HTTP.sessionOverride?.invalidateAndCancel()
        HTTP.sessionOverride = nil
        StubURLProtocol.uninstall()
        Settings.shared.flushPersistence()
        PersistenceWriter.shared.perform {}
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: Rules

    func testPromptRuleMatchesNuvio() {
        XCTAssertEqual(StillWatching.defaultThreshold, 3)
        XCTAssertEqual(StillWatching.countdownSeconds, 60)
        XCTAssertEqual(StillWatching.clamp(0), 2)
        XCTAssertEqual(StillWatching.clamp(4), 4)
        XCTAssertEqual(StillWatching.clamp(99), 6)
        func ask(_ enabled: Bool = true, _ autoplay: Bool = true, _ next: Bool = true, _ count: Int = 3, _ threshold: Int = 3) -> Bool {
            StillWatching.shouldPrompt(enabled: enabled, autoplayNext: autoplay, hasNext: next,
                                       consecutiveAutoPlays: count, threshold: threshold)
        }
        XCTAssertTrue(ask())
        XCTAssertTrue(ask(true, true, true, 4))
        XCTAssertFalse(ask(true, true, true, 2))
        XCTAssertFalse(ask(false))
        XCTAssertFalse(ask(true, false))
        XCTAssertFalse(ask(true, true, false))
        // Out-of-range thresholds are clamped, never zero.
        XCTAssertFalse(ask(true, true, true, 1, 0))
        XCTAssertTrue(ask(true, true, true, 2, 0))
        XCTAssertFalse(ask(true, true, true, 5, 9))
        XCTAssertEqual(StillWatching.nextCount(current: 2, automatic: true), 3)
        XCTAssertEqual(StillWatching.nextCount(current: 5, automatic: false), 0)

        var settings = PlaybackSettings()
        XCTAssertFalse(settings.upNext.stillWatching, "off by default, as upstream")
        XCTAssertFalse(StillWatching.shouldPrompt(settings, hasNext: true, consecutiveAutoPlays: 9))
        settings.upNext.stillWatching = true
        settings.upNext.stillWatchingThreshold = 2
        XCTAssertTrue(StillWatching.shouldPrompt(settings, hasNext: true, consecutiveAutoPlays: 2))
        settings.autoplayNextEpisode = false
        XCTAssertFalse(StillWatching.shouldPrompt(settings, hasNext: true, consecutiveAutoPlays: 2))
    }

    func testStreakCountsOnlyAutomaticChainsToTheArmedEpisode() {
        let one = StillWatchingStreak.key(itemID: "show", season: 1, episode: 1)
        let two = StillWatchingStreak.key(itemID: "show", season: 1, episode: 2)
        let three = StillWatchingStreak.key(itemID: "show", season: 1, episode: 3)
        XCTAssertNil(StillWatchingStreak.key(itemID: "movie", season: nil, episode: nil))
        XCTAssertNil(StillWatchingStreak.key(itemID: "", season: 1, episode: 1))
        XCTAssertNil(StillWatchingStreak.key(itemID: nil, season: 1, episode: 1))
        XCTAssertNotEqual(one, two)

        var streak = StillWatchingStreak()
        XCTAssertEqual(streak.began(one), 0)
        streak.advancing(to: two, automatic: true)
        XCTAssertEqual(streak.began(two), 1)
        // A restart of the same episode (source swap, fallback) keeps the count.
        XCTAssertEqual(streak.began(two), 1)
        streak.advancing(to: three, automatic: true)
        XCTAssertEqual(streak.began(three), 2)
        // An explicit Next starts over.
        streak.advancing(to: one, automatic: false)
        XCTAssertEqual(streak.began(one), 0)
        streak.advancing(to: two, automatic: true)
        XCTAssertEqual(streak.began(two), 1)
        // A pending advance that never arrived does not count for another play.
        streak.advancing(to: three, automatic: true)
        XCTAssertEqual(streak.began(one), 0)
        XCTAssertNil(streak.pending)
        // A movie or unknown item always starts over.
        streak.advancing(to: two, automatic: true)
        XCTAssertEqual(streak.began(two), 1)
        XCTAssertEqual(streak.began(nil), 0)
        streak.advancing(to: two, automatic: true)
        XCTAssertEqual(streak.began(two), 1)
        streak.answered()
        XCTAssertEqual(streak.count, 0)
        XCTAssertEqual(streak.began(two), 0)
        streak.reset()
        XCTAssertEqual(streak, StillWatchingStreak())
    }

    func testPromptOpensOnceAndResumeAfterPauseAnswers() {
        var prompt = StillWatchingPrompt()
        XCTAssertFalse(prompt.pauseChanged(false))
        XCTAssertFalse(prompt.open(now: .nan, paused: false))
        XCTAssertTrue(prompt.open(now: 100, paused: false))
        XCTAssertFalse(prompt.open(now: 101, paused: false), "never opens twice")
        XCTAssertTrue(prompt.isOpen)
        XCTAssertEqual(prompt.remaining(now: 100), 60)
        XCTAssertEqual(prompt.remaining(now: 130.2), 30)
        XCTAssertFalse(prompt.expired(now: 159.9))
        XCTAssertTrue(prompt.expired(now: 160))
        // A resume without a pause first (the app's own pause still in flight) is no answer.
        XCTAssertFalse(prompt.pauseChanged(false))
        XCTAssertFalse(prompt.pauseChanged(true))
        XCTAssertTrue(prompt.pauseChanged(false))
        XCTAssertFalse(prompt.isOpen)
        XCTAssertTrue(prompt.resolved)
        XCTAssertFalse(prompt.open(now: 200, paused: true), "an answered prompt never reopens")
        XCTAssertEqual(prompt.remaining(now: 200), 0)
        XCTAssertFalse(prompt.expired(now: 999))

        var paused = StillWatchingPrompt()
        XCTAssertTrue(paused.open(now: 0, paused: true, seconds: 0))
        XCTAssertEqual(paused.remaining(now: 0), 1, "at least one second")
        XCTAssertTrue(paused.pauseChanged(false), "an already paused player counts as the pause")
    }

    // MARK: Card protocol

    func testCardRequestsRouteExplicitAutomaticAndPromptReplies() {
        let session = UUID()
        let id = session.uuidString
        var action = UpNextAction()
        XCTAssertNil(action.request(nil, session: session))
        XCTAssertNil(action.request("play|" + UUID().uuidString, session: session), "stale session")
        XCTAssertNil(action.request("bogus|" + id, session: session))
        XCTAssertNil(action.request("play|" + id + String(repeating: "x", count: 64), session: session))
        XCTAssertEqual(action.request("ask|" + id, session: session), .ask)
        XCTAssertEqual(action.request("exit|" + id, session: session), .exit)
        XCTAssertFalse(action.dismissed, "ask and exit leave the card to the app")
        XCTAssertEqual(action.request("auto|" + id, session: session, holdAutomatic: true), .ask)
        XCTAssertFalse(action.dismissed, "a held countdown does not spend the card")
        XCTAssertEqual(action.request("auto|" + id, session: session), .automatic)
        XCTAssertTrue(action.dismissed)
        XCTAssertNil(action.request("play|" + id, session: session), "spent")

        var play = UpNextAction()
        XCTAssertTrue(play.clicked("play|" + id, session: session))
        var countdown = UpNextAction()
        XCTAssertFalse(countdown.clicked("auto|" + id, session: session), "a countdown is not a click")
        var dismiss = UpNextAction()
        XCTAssertEqual(dismiss.request("dismiss|" + id, session: session), .dismiss)
        XCTAssertFalse(dismiss.atEnd(enabled: true, ready: true, position: 2400, duration: 2400))
        var manual = UpNextAction()
        manual.dismiss()
        XCTAssertTrue(manual.dismissed)
    }

    // MARK: Saved settings

    func testOlderSavedSettingsKeepTheirValuesAndClamp() throws {
        let decoder = JSONDecoder()
        let upNext = try decoder.decode(UpNextPreferences.self, from: Data(#"{"percentage":98,"reuseGroup":true}"#.utf8))
        XCTAssertEqual(upNext.percentage, 98)
        XCTAssertTrue(upNext.reuseGroup)
        XCTAssertFalse(upNext.stillWatching)
        XCTAssertEqual(upNext.stillWatchingThreshold, 3)
        let wide = try decoder.decode(UpNextPreferences.self, from: Data(#"{"stillWatching":true,"stillWatchingThreshold":40}"#.utf8))
        XCTAssertTrue(wide.stillWatching)
        XCTAssertEqual(wide.stillWatchingThreshold, 6)
        var saved = UpNextPreferences()
        saved.stillWatching = true
        saved.stillWatchingThreshold = 5
        XCTAssertEqual(try decoder.decode(UpNextPreferences.self, from: JSONEncoder().encode(saved)), saved)

        let style = try decoder.decode(SubtitleStyle.self, from: Data(#"{"fontSize":130,"outlineWidth":3}"#.utf8))
        XCTAssertEqual(style.fontSize, 130)
        XCTAssertEqual(style.outlineWidth, 3)
        XCTAssertFalse(style.shadowEnabled)
        XCTAssertEqual(style.shadowOpacity, 75)
        XCTAssertEqual(style.shadowSize, 2)
        XCTAssertFalse(style.customizeASS)
        let wild = try decoder.decode(SubtitleStyle.self, from: Data(#"{"shadowOpacity":400,"shadowSize":0}"#.utf8))
        XCTAssertEqual(wild.shadowOpacity, 100)
        XCTAssertEqual(wild.shadowSize, 1)
        var custom = SubtitleStyle()
        custom.shadowEnabled = true
        custom.shadowOpacity = 40
        custom.shadowSize = 6
        custom.customizeASS = true
        XCTAssertEqual(try decoder.decode(SubtitleStyle.self, from: JSONEncoder().encode(custom)), custom)
        XCTAssertEqual(try decoder.decode(PlaybackSettings.self, from: Data("{}".utf8)).upNext.stillWatching, false)
    }

    // MARK: Subtitle shadow

    func testShadowMappingMatchesNuvio() throws {
        var style = SubtitleStyle()
        XCTAssertNil(SubtitleRendering.shadow(for: style), "off by default")
        XCTAssertNil(SubtitleRendering.assOverride(for: style))
        style.shadowEnabled = true
        // Background on: full-strength hard shadow.
        let boxed = try XCTUnwrap(SubtitleRendering.shadow(for: style))
        XCTAssertEqual(boxed, .init(color: "#BF000000", offset: 2, blur: 0, outlineColor: "#FF000000", outlineSize: 1.5))
        // No background, outlined: softened and lightened (191 × 0.47 → 90).
        style.backgroundEnabled = false
        let soft = try XCTUnwrap(SubtitleRendering.shadow(for: style))
        XCTAssertEqual(soft, .init(color: "#5A000000", offset: 2, blur: 2, outlineColor: "#FF000000", outlineSize: 1.5))
        // A zero-opacity box counts as no background.
        style.backgroundEnabled = true
        style.backgroundOpacity = 0
        XCTAssertEqual(SubtitleRendering.shadow(for: style), soft)
        // No background, no outline: the clear glyph guard and the full alpha.
        style.outlineEnabled = false
        style.shadowSize = 8
        let guarded = try XCTUnwrap(SubtitleRendering.shadow(for: style))
        XCTAssertEqual(guarded, .init(color: "#BF000000", offset: 8, blur: 4, outlineColor: "#00000000", outlineSize: 1))
        style.shadowSize = 1
        XCTAssertEqual(SubtitleRendering.shadow(for: style)?.blur, 1.5)
        style.shadowOpacity = 100
        XCTAssertEqual(SubtitleRendering.shadow(for: style)?.color, "#FF000000")
        style.shadowOpacity = 0
        XCTAssertEqual(SubtitleRendering.shadow(for: style)?.color, "#00000000")
        style.customizeASS = true
        XCTAssertEqual(SubtitleRendering.assOverride(for: style), "force")
        XCTAssertEqual(SubtitleRendering.color("#1a2b3c", alpha: 128), "#801A2B3C")
        XCTAssertEqual(SubtitleRendering.color("fff", alpha: 300), "#FFFFF000")
    }

    // MARK: Sessions

    private struct Harness {
        let event: (String, Any?) -> Void
        let id: String
        let stop: () -> Void
    }

    @MainActor private final class Log {
        var next = 0
        var auto = 0
        var outcomes: [StillWatching.Outcome] = []
    }

    private func session(embedded: Bool, streak: Int, seconds: Int = 60, log: Log) throws -> Harness {
        let url = URL(string: "https://media.invalid/episode")!
        let hooks = PlaybackTestHooks(events: AsyncStream { $0.finish() })
        let event: (String, Any?) -> Void
        let sample: () -> PlaybackControlSample?
        let stop: () -> Void
        if embedded {
            let s = EmbeddedPlaybackSession(url: url, identity: identity, source: nil, torrentID: nil, fileID: nil, torboxKey: "",
                properties: [:], script: nil, timeline: nil, onState: { _ in }, onTelemetry: { _ in },
                onNext: { log.next += 1 }, onAnotherSource: {}, hooks: hooks)
            s.autoplayStreak = streak
            s.stillWatchingSeconds = seconds
            s.onAutoNext = { log.auto += 1 }
            s.onStillWatching = { log.outcomes.append($0) }
            s.start(); sample = { s.playbackControlSample }; event = { s.handle($0, $1) }; stop = { s.stop() }
        } else {
            let s = DaemonPlaybackSession(url: url, identity: identity, source: nil, torrentID: nil, fileID: nil, torboxKey: "",
                properties: [:], script: nil, timeline: nil, onState: { _ in }, onTelemetry: { _ in },
                onNext: { log.next += 1 }, onAnotherSource: {}, hooks: hooks)
            s.autoplayStreak = streak
            s.stillWatchingSeconds = seconds
            s.onAutoNext = { log.auto += 1 }
            s.onStillWatching = { log.outcomes.append($0) }
            s.start(); sample = { s.playbackControlSample }; stop = { s.stop() }
            event = { name, value in s.handle(name: name, number: value as? Double, flag: value as? Bool, text: value as? String) }
        }
        event("playback-restart", nil)
        event("time-pos", 2380.0)
        return Harness(event: event, id: try XCTUnwrap(sample()?.sessionID).uuidString, stop: stop)
    }

    private func enable(threshold: Int = 2) {
        Settings.shared.playback.upNext.stillWatching = true
        Settings.shared.playback.upNext.stillWatchingThreshold = threshold
    }

    func testResumingWhileAskedKeepsWatchingWithoutAutoplay() throws {
        enable()
        for embedded in [false, true] {
            let log = Log()
            let s = try session(embedded: embedded, streak: 2, log: log)
            s.event("user-data/fastio-next", "ask|" + UUID().uuidString)
            s.event("pause", true); s.event("pause", false)
            XCTAssertTrue(log.outcomes.isEmpty, "a stale session never asks")
            s.event("user-data/fastio-next", "ask|" + s.id)
            s.event("pause", false)
            XCTAssertTrue(log.outcomes.isEmpty, "resume without the pause is no answer")
            s.event("pause", true)
            s.event("pause", false)
            XCTAssertEqual(log.outcomes, [.kept])
            s.event("user-data/fastio-next", "ask|" + s.id)
            s.event("pause", true); s.event("pause", false)
            XCTAssertEqual(log.outcomes, [.kept], "never asks twice")
            s.event("time-pos", 2399.0)
            s.event("eof-reached", true)
            s.event("end-file", "eof")
            XCTAssertEqual(log.next + log.auto, 0, "keeping this episode skips its autoplay")
            s.stop()
        }
    }

    func testCountdownAtThresholdAsksAndExitStops() throws {
        enable()
        for embedded in [false, true] {
            for reply in ["exit", "dismiss"] {
                let log = Log()
                let s = try session(embedded: embedded, streak: 2, log: log)
                s.event("user-data/fastio-next", "auto|" + s.id)
                XCTAssertEqual(log.auto + log.next, 0, "the countdown is held and asks instead")
                s.event("user-data/fastio-next", reply + "|" + s.id)
                XCTAssertEqual(log.outcomes, [.exited], reply)
                s.event("pause", true); s.event("pause", false)
                XCTAssertEqual(log.outcomes, [.exited])
                s.stop()
            }
        }
    }

    func testContinueAdvancesAndBelowThresholdAutoplays() throws {
        enable(threshold: 3)
        for embedded in [false, true] {
            let asked = Log()
            let s = try session(embedded: embedded, streak: 3, log: asked)
            s.event("user-data/fastio-next", "ask|" + s.id)
            s.event("user-data/fastio-next", "play|" + s.id)
            XCTAssertEqual(asked.next, 1, "Continue is an explicit advance")
            XCTAssertEqual(asked.auto, 0)
            s.event("pause", true); s.event("pause", false)
            XCTAssertTrue(asked.outcomes.isEmpty)
            s.stop()

            let quiet = Log()
            let below = try session(embedded: embedded, streak: 2, log: quiet)
            below.event("user-data/fastio-next", "ask|" + below.id)
            below.event("pause", true); below.event("pause", false)
            XCTAssertTrue(quiet.outcomes.isEmpty, "below the threshold the card never asks")
            below.event("user-data/fastio-next", "auto|" + below.id)
            XCTAssertEqual(quiet.auto, 1)
            XCTAssertEqual(quiet.next, 0)
            below.stop()
        }
        Settings.shared.playback.upNext.stillWatching = false
        let off = Log()
        let s = try session(embedded: true, streak: 6, log: off)
        s.event("user-data/fastio-next", "auto|" + s.id)
        XCTAssertEqual(off.auto, 1, "off by default: a long chain keeps autoplaying")
        s.stop()
    }

    func testUnansweredPromptExitsWhenTheCountdownEnds() async throws {
        enable()
        for embedded in [false, true] {
            let log = Log()
            let s = try session(embedded: embedded, streak: 2, seconds: 1, log: log)
            s.event("user-data/fastio-next", "ask|" + s.id)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertTrue(log.outcomes.isEmpty)
            try await Task.sleep(for: .milliseconds(1400))
            XCTAssertEqual(log.outcomes, [.exited])
            s.stop()

            let stopped = Log()
            let early = try session(embedded: embedded, streak: 2, seconds: 1, log: stopped)
            early.event("user-data/fastio-next", "ask|" + early.id)
            early.stop()
            try await Task.sleep(for: .milliseconds(1400))
            XCTAssertTrue(stopped.outcomes.isEmpty, "teardown cancels the countdown")
        }
    }
}
