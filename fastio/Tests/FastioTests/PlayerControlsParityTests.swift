import Foundation
import XCTest
@testable import Fastio

/// No player process, WindowServer, profile files or network fixtures.
@MainActor
final class PlayerControlsParityTests: XCTestCase {
    @MainActor
    private final class MenuFixture {
        var playback = PlaybackSettings()
        var profile = UUID()
        var writes: [[String]] = []
        lazy var menu: PlayerMenuModel = {
            let model = PlayerMenuModel(defaults: nil,
                playback: { [weak self] in self?.playback ?? PlaybackSettings() },
                savePlayback: { [weak self] in self?.playback = $0 },
                activeProfile: { [weak self] in self?.profile })
            model.setProperty = { [weak self] name, value in self?.writes.append([name, value]) }
            return model
        }()
    }

    private func payload(_ serial: Int, kind: String = "tracks", tab: String = "sub",
                         codec: String = "SubRip", secondary: Bool = true) -> String {
        let secondaryID = secondary ? #""no""# : "null"
        return """
        {"session":\(serial),"kind":"\(kind)","requestedTab":"\(tab)",
         "origin":[0.9,0.9,0.04,0.04],"right":0.97,"bottom":0.8,
         "subs":[{"id":"no","name":"Off","selected":false},
                 {"id":"1","name":"English","meta":"\(codec)","selected":true},
                 {"id":"2","name":"French","selected":false},
                 {"id":"3","name":"Hindi","selected":false},
                 {"id":"4","name":"Telugu","selected":false}],
         "audio":[{"id":"5","name":"Original","selected":true},{"id":"6","name":"Dub","selected":false}],
         "speeds":[{"id":"1","name":"1×","selected":true},{"id":"1.25","name":"1.25×","selected":false}],
         "secondaryID":\(secondaryID),"secondaryDelay":0,"secondaryPosition":50,
         "scale":1,"boxed":false,"delay":0.2,"audioDelay":0.05}
        """
    }

    func testOutlineUsesSavedWidthStepsAndClampsWithoutDuplicateWrites() throws {
        let fixture = MenuFixture()
        fixture.playback.subtitleStyle = SubtitleStyle(fontSize: 115, outlineWidth: 2.5, delaySeconds: 0.4)
        let original = fixture.playback.subtitleStyle
        let menu = fixture.menu
        menu.receive(payload(1))
        XCTAssertTrue(menu.canEditOutline)
        XCTAssertEqual(menu.outlineWidth, 2.5)
        menu.nudgeOutlineWidth(0.5)
        menu.receive(payload(1, tab: "audio")) // An OSC refresh does not carry a width.
        XCTAssertEqual(menu.outlineWidth, 3)
        XCTAssertEqual(menu.tab, .sub)
        menu.nudgeOutlineWidth(-0.5)
        menu.setOutlineWidth(1.76)
        menu.setOutlineWidth(200)
        menu.nudgeOutlineWidth(0.5)
        XCTAssertEqual(menu.outlineWidth, 4)
        menu.setOutlineWidth(-0.25)
        menu.nudgeOutlineWidth(-0.5)
        menu.nudgeOutlineWidth(.infinity)
        menu.setOutlineWidth(.nan)
        menu.setOutlineWidth(-.infinity)
        XCTAssertEqual(menu.outlineWidth, 0)
        XCTAssertEqual(fixture.writes, ["3.0", "2.5", "2.0", "4.0", "0.0"].map { ["sub-border-size", $0] })
        XCTAssertEqual(fixture.playback.assSubtitleStyle, original)
        XCTAssertEqual(fixture.playback.subtitleStyle.fontSize, original.fontSize)
        XCTAssertEqual(fixture.playback.subtitleStyle.delaySeconds, original.delaySeconds)
        XCTAssertEqual(menu.payload?.delay, 0.2)
        menu.close()
        menu.receive(payload(2))
        XCTAssertEqual(menu.outlineWidth, 0)
        let data = try JSONEncoder().encode(fixture.playback)
        XCTAssertEqual(try JSONDecoder().decode(PlaybackSettings.self, from: data), fixture.playback)
    }

    func testOutlineOffRetainsChoiceAndHonoursTransparentShadowGuard() {
        let fixture = MenuFixture()
        fixture.playback.subtitleStyle = SubtitleStyle(backgroundEnabled: false, outlineWidth: 2)
        fixture.playback.subtitleStyle.shadowEnabled = true
        let menu = fixture.menu
        menu.receive(payload(1))
        menu.setOutlineEnabled(false)
        menu.setOutlineEnabled(false)
        menu.nudgeOutlineWidth(0.5)
        XCTAssertFalse(menu.outlineEnabled)
        XCTAssertEqual(menu.outlineWidth, 2)
        XCTAssertEqual(fixture.writes, [["sub-border-size", "1.0"], ["sub-border-color", "#00000000"],
                                        ["sub-back-color", "#BF000000"]])
        menu.setOutlineEnabled(true)
        XCTAssertTrue(menu.outlineEnabled)
        XCTAssertEqual(Array(fixture.writes.suffix(3)), [["sub-border-size", "2.0"], ["sub-border-color", "#FF000000"],
                                                         ["sub-back-color", "#5A000000"]])
        menu.setOutlineWidth(0)
        XCTAssertEqual(menu.outlineWidth, 0)
        XCTAssertTrue(menu.outlineEnabled)
        XCTAssertEqual(fixture.writes.dropFirst(6).first, ["sub-border-size", "1.0"])
    }

    func testASSOptInIsIndependentAndNeverGuessedFromTrackTitle() {
        let fixture = MenuFixture()
        let menu = fixture.menu
        menu.receive(payload(1, codec: "Commentary · ASS · External"))
        XCTAssertFalse(menu.canEditOutline)
        menu.setOutlineWidth(3)
        menu.setOutlineEnabled(false)
        XCTAssertTrue(fixture.writes.isEmpty)
        XCTAssertNil(fixture.playback.assSubtitleStyle)
        fixture.playback.assSubtitleStyle = SubtitleStyle(outlineWidth: 3)
        fixture.playback.assSubtitleStyle?.customizeASS = true
        menu.receive(payload(1, codec: "SSA"))
        XCTAssertTrue(menu.canEditOutline)
        menu.nudgeOutlineWidth(-0.5)
        XCTAssertEqual(fixture.playback.effectiveASSStyle.outlineWidth, 2.5)
        XCTAssertEqual(fixture.playback.subtitleStyle.outlineWidth, 1.5)
        menu.receive(payload(1, codec: "ASS · SubRip"))
        XCTAssertEqual(menu.outlineWidth, 1.5)
        menu.setOutlineWidth(0.5)
        let profiles = SubtitleRendering.profiles(fixture.playback).split(separator: "\n")
        XCTAssertEqual(profiles.compactMap { $0.split(separator: "|").dropFirst(3).first.map(String.init) },
                       ["0.500", "2.500"])
    }

    func testMenuTransitionsRejectLateActionsAndKeepTheNewSessionOpen() throws {
        let fixture = MenuFixture()
        let menu = fixture.menu
        menu.receive(payload(1, tab: "audio"))
        XCTAssertEqual(menu.tab, .audio)
        menu.switchTab(.sub)
        XCTAssertTrue(menu.rows.contains(.more(1)))
        menu.showAllTracks(true)
        menu.receive(payload(1, tab: "audio"))
        XCTAssertTrue(menu.showsAllTracks)
        menu.switchTab(.secondary)
        XCTAssertFalse(menu.showsAllTracks)
        XCTAssertFalse(menu.canEditOutline)
        menu.nudgeOutlineWidth(0.5)
        menu.receive(payload(1, secondary: false))
        XCTAssertEqual(menu.tab, .sub)
        menu.switchTab(.secondary)
        XCTAssertEqual(menu.tab, .sub)
        menu.switchTab(.audio)
        menu.setOutlineWidth(3)
        menu.setScale(1.25)
        menu.setBoxed(true)
        XCTAssertTrue(fixture.writes.isEmpty)
        menu.receive(payload(2, kind: "speed"))
        menu.switchTab(.sub)
        menu.showAllTracks(true)
        XCTAssertEqual(menu.tab, .speed)
        XCTAssertFalse(menu.showsAllTracks)
        let speed = try XCTUnwrap(menu.entries.last)
        menu.select(speed)
        XCTAssertEqual(menu.entries.first(where: \.selected)?.id, "1.25")
        menu.receive(payload(3))
        menu.receive(payload(2, kind: "speed"))
        menu.receive("{")
        XCTAssertEqual(menu.tab, .sub)
        XCTAssertEqual(menu.payload?.session, 3)
        menu.close()
        menu.close()
        menu.receive(payload(3))
        menu.select(speed)
        menu.nudgeOutlineWidth(0.5)
        XCTAssertFalse(menu.isPresented)
        XCTAssertEqual(fixture.writes, [["speed", "1.25"], ["user-data/fastio-menu-closed", "3"]])
        menu.receive(payload(4))
        XCTAssertTrue(menu.isPresented)
        fixture.profile = UUID()
        menu.setOutlineEnabled(false)
        menu.setOutlineWidth(4)
        menu.nudgeDelay(0.1)
        menu.select(try XCTUnwrap(menu.entries.last))
        XCTAssertEqual(fixture.writes.count, 2)
        XCTAssertEqual(fixture.playback.subtitleStyle, SubtitleStyle())
        menu.receive("")
        XCTAssertFalse(menu.isPresented)
        XCTAssertEqual(fixture.writes.count, 2)
    }

    func testStyleInteractionCancelsDismissAfterPickAndRefreshKeepsPanelOpen() async throws {
        let fixture = MenuFixture()
        let menu = fixture.menu
        menu.receive(payload(1))
        menu.select(try XCTUnwrap(menu.entries.first { $0.id == "2" }))
        menu.nudgeOutlineWidth(0.5)
        // A pick would normally dismiss after 220 ms. Wait past that deadline.
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(menu.isPresented)
        XCTAssertTrue(menu.expanded)
        XCTAssertTrue(menu.contentVisible)
        menu.receive(payload(1, tab: "audio"))
        XCTAssertEqual(menu.tab, .sub)
        XCTAssertEqual(menu.outlineWidth, 2)
        XCTAssertTrue(menu.expanded)
        menu.receive(payload(2, kind: "speed"))
        XCTAssertTrue(menu.expanded)
        XCTAssertTrue(menu.contentVisible)
        menu.tapOutside(at: .zero)
        XCTAssertFalse(menu.isPresented)
        XCTAssertEqual(fixture.writes, [["sid", "2"], ["sub-border-size", "2.0"], ["user-data/fastio-menu-closed", "2"]])
    }

    func testOutOfRangeSavedWidthsAndInvalidMenuSessionsAreSafe() {
        XCTAssertEqual(PlayerSubtitleOutline.width(-99), 0)
        XCTAssertEqual(PlayerSubtitleOutline.width(99), 4)
        XCTAssertEqual(PlayerSubtitleOutline.width(.nan), SubtitleStyle().outlineWidth)
        let fixture = MenuFixture()
        fixture.menu.receive(payload(-1))
        fixture.menu.receive(payload(1).replacingOccurrences(of: #""session":1"#, with: #""session":1.5"#))
        fixture.menu.receive(payload(1).replacingOccurrences(of: #""session":1"#, with: #""session":1e99"#))
        XCTAssertFalse(fixture.menu.isPresented)
        XCTAssertTrue(fixture.writes.isEmpty)
    }

    private let sizes = [
        CGSize(width: 1440, height: 900), CGSize(width: 1024, height: 680), CGSize(width: 720, height: 480)
    ]

    private func player(session: UUID = UUID(), filename: String? = nil) -> NuvioPlaybackModel {
        let next = NextEpisodePlan(videoID: "next", season: 1, episode: 3, title: "North Coast",
                                   itemID: "coast", mediaType: "series", playbackKey: "coast:1:3", addonManifests: [])
        var identity = PlaybackIdentity(itemID: "coast", mediaType: .series, title: "North Coast",
                                        season: 1, episode: 2, resumeSeconds: 0, nextEpisode: next)
        identity.captionRequest = AddonCaptionRequest(type: "series", videoID: "coast:1:2", filename: filename)
        var prefs = PlayerInterfacePreferences()
        prefs.showParentalGuide = false
        prefs.pauseOverlayEnabled = false
        let model = NuvioPlaybackModel(identity: identity, session: session, prefs: prefs,
                                       timer: PlayerSleepTimer(), sizing: .fit, player: nil)
        model.receive(.init(name: "playback-restart", value: 0.0))
        model.receive(.init(name: "user-data/fastio-rail", value: "30|7200|0|0|0|0|0|1"))
        model.receive(.init(name: "user-data/fastio-chapters", value: #"[{"time":0},{"time":90}]"#))
        return model
    }

    func testDesktopFramesAndHitTestingKeepTheMovieAndOSCUnobstructed() throws {
        let model = player()
        defer { model.teardown() }
        for size in sizes {
            let m = NuvioPlayerMetrics(size)
            let bounds = CGRect(origin: .zero, size: size)
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            for longClock in [false, true] {
                let layout = m.transport(actions: model.actions, longClock: longClock)
                let frames = layout.frames.merging(m.toolbar(locked: false)) { first, _ in first }
                model.hitAreas = frames
                XCTAssertLessThanOrEqual(layout.requiredWidth, m.railWidth, "\(size)")
                XCTAssertEqual(Set(layout.direct + layout.overflow), Set(model.actions))
                XCTAssertTrue(Set(layout.direct).isDisjoint(with: layout.overflow))
                XCTAssertTrue(layout.overflow.contains(.timer))
                XCTAssertTrue(layout.overflow.contains(.cache))
                for action in [NuvioPlayerAction.playPause, .sizing, .speed, .subtitles, .audio,
                               .runtime, .mute, .volume, .more, .pip, .fullscreen, .lock, .close] {
                    XCTAssertNotNil(frames[action], "\(action) missing at \(size)")
                }
                for (action, frame) in frames {
                    XCTAssertTrue(bounds.contains(frame), "\(action) \(frame) in \(size)")
                    XCTAssertGreaterThanOrEqual(min(frame.width, frame.height), 36)
                    XCTAssertTrue(model.hits(CGPoint(x: frame.midX, y: frame.midY)))
                    XCTAssertFalse(frame.intersects(m.seekTarget), "\(action) intercepts seek")
                    XCTAssertFalse(frame.intersects(m.upNextFrame), "\(action) intercepts Up Next")
                    XCTAssertFalse(frame.intersects(m.skipFrame(floating: false)), "\(action) intercepts Skip")
                    for (other, target) in frames where other != action {
                        XCTAssertFalse(frame.intersects(target), "\(action) intersects \(other) at \(size)")
                    }
                }
                XCTAssertFalse(model.hits(center))
                XCTAssertFalse(model.hits(CGPoint(x: center.x, y: m.railY)))
                XCTAssertFalse(model.hits(CGPoint(x: m.upNextFrame.midX, y: m.upNextFrame.midY)))
                XCTAssertFalse(m.upNextFrame.intersects(m.seekTarget))
                XCTAssertFalse(m.skipFrame(floating: false).intersects(m.seekTarget))
                XCTAssertLessThanOrEqual(m.inset + m.titleWidth(upNext: true) + 12, m.upNextFrame.minX + 0.001)
                let play = try XCTUnwrap(frames[.playPause])
                XCTAssertGreaterThan(play.minY, m.seekTarget.maxY)
                XCTAssertEqual(play.midY, size.height - m.bottom - m.barHeight / 2)
                XCTAssertEqual(try XCTUnwrap(frames[.volume]).maxX, size.width - m.inset - layout.padding)
                if size.width == 1440 {
                    XCTAssertEqual(m.inset, 28)
                    XCTAssertEqual(m.railY, 803)
                    XCTAssertEqual(m.railHeight, 10)
                    XCTAssertEqual(play.width, 48)
                    XCTAssertEqual(try XCTUnwrap(frames[.backward]).midX - play.midX, 58)
                    XCTAssertEqual(layout.volumeWidth, 150)
                } else if size.width == 720 {
                    XCTAssertTrue(layout.labelsVisible)
                    XCTAssertEqual(layout.direct, [.playPause, .sizing, .speed, .subtitles, .audio])
                    XCTAssertTrue(layout.overflow.contains(.episodes))
                }
            }
        }
    }

    func testSmallWindowsRetainCommandsAndPiPSkipClearsSystemControls() throws {
        let model = player()
        defer { model.teardown() }
        for width in [320, 420, 539, 540, 640, 699, 700, 719, 767, 768, 979, 980, 1023, 1024, 1080, 1439, 1440] {
            let m = NuvioPlayerMetrics(CGSize(width: CGFloat(width), height: 440))
            let layout = model.transport(m)
            XCTAssertLessThanOrEqual(layout.requiredWidth, m.railWidth + 0.001, "Width \(width)")
            XCTAssertEqual(layout.direct.first, .playPause)
            XCTAssertEqual(layout.direct.contains(.forward), layout.direct.contains(.backward))
            XCTAssertEqual(Set(layout.direct + layout.overflow), Set(model.actions))
            XCTAssertLessThan(try XCTUnwrap(layout.frames[.runtime]).maxX, try XCTUnwrap(layout.frames[.mute]).minX)
            XCTAssertLessThan(try XCTUnwrap(layout.frames[.mute]).maxX, try XCTUnwrap(layout.frames[.volume]).minX)
        }
        let pip = NuvioPlayerMetrics(CGSize(width: 320, height: 180))
        let nativeControls = CGRect(x: 320 - 10 - 82, y: 180 - 10 - 30, width: 82, height: 30)
        XCTAssertFalse(pip.skipFrame(floating: true).intersects(nativeControls))
        XCTAssertTrue(CGRect(origin: .zero, size: pip.viewport).contains(pip.skipFrame(floating: true)))
    }

    func testMenuAnchorsFollowButtonsAndStayAboveSeekTarget() throws {
        let menu = try XCTUnwrap(PlayerMenuPayload.decode(payload(8)))
        let model = player()
        defer { model.teardown() }
        for size in sizes {
            let m = NuvioPlayerMetrics(size)
            let frames = model.transport(m).frames
            let classic = PlayerMenuView.panelRect(menu, in: size, rowCount: 6, tab: .sub,
                                                   showsOutline: false, anchor: nil)
            XCTAssertEqual(classic.maxX, size.width * 0.97, accuracy: 0.001)
            XCTAssertEqual(classic.maxY, size.height * 0.8, accuracy: 0.001)
            XCTAssertEqual(PlayerMenuView.footerHeight(for: .sub, showsOutline: false), 124)
            let tabs: [(PlayerMenuTab, NuvioPlayerAction, CGFloat)] = [(.sub, .subtitles, 200), (.secondary, .subtitles, 86),
                                                                      (.audio, .audio, 86), (.speed, .speed, 0)]
            for (tab, action, footer) in tabs {
                let button = try XCTUnwrap(frames[action])
                XCTAssertEqual(PlayerMenuView.footerHeight(for: tab, showsOutline: true), footer)
                let panel = PlayerMenuView.panelRect(menu, in: size, rowCount: 40, tab: tab,
                                                     showsOutline: true, anchor: button)
                XCTAssertTrue(CGRect(origin: .zero, size: size).contains(panel))
                XCTAssertLessThan(panel.maxY, m.seekTarget.minY)
                XCTAssertLessThanOrEqual(panel.minX, button.midX)
                XCTAssertGreaterThanOrEqual(panel.maxX, button.midX)
                let chrome = 2 * PlayerMenuView.pad + footer + (tab == .speed ? 0 : PlayerMenuView.tabHeight)
                XCTAssertGreaterThanOrEqual(panel.height - chrome, 2 * PlayerMenuView.rowHeight)
            }
        }
    }

    func testUpNextDismissalWinsAgainstCountdownRestartAndEOF() {
        let session = UUID()
        let model = player(session: session)
        defer { model.teardown() }
        var action = UpNextAction()
        let key = "user-data/fastio-next"
        let stale = "dismiss|" + UUID().uuidString
        let dismiss = "dismiss|" + session.uuidString
        model.receive(.init(name: "user-data/fastio-skip-prompt", value: "7000|7200|Outro"))
        XCTAssertTrue(model.showsSkip(floating: false))
        XCTAssertTrue(model.actions.contains(.next))
        model.receive(.init(name: "user-data/fastio-rail", value: "7190|7200|0|0|0|0|0|0"))
        XCTAssertTrue(model.upNextVisible)
        XCTAssertFalse(model.showsSkip(floating: false))
        XCTAssertFalse(model.actions.contains(.next))
        model.receive(.init(name: key, value: stale))
        XCTAssertNil(action.request(stale, session: session))
        XCTAssertTrue(model.upNextVisible)
        XCTAssertEqual(action.request(dismiss, session: session), .dismiss)
        model.receive(.init(name: key, value: dismiss))
        XCTAssertFalse(model.upNextVisible)
        XCTAssertTrue(model.showsSkip(floating: false))
        XCTAssertTrue(model.upNextDismissed)
        for kind in ["auto", "dismiss", "play", "ask"] {
            let late = kind + "|" + session.uuidString
            XCTAssertNil(action.request(late, session: session))
            model.receive(.init(name: key, value: late))
        }
        model.receive(.init(name: "playback-restart", value: 30.0))
        model.receive(.init(name: "user-data/fastio-rail", value: "30|7200|0|0|0|0|0|1"))
        XCTAssertFalse(model.actions.contains(.next))
        XCTAssertFalse(action.atEnd(enabled: true, ready: true, position: 7200, duration: 7200))
        var fresh = UpNextAction()
        XCTAssertTrue(fresh.atEnd(enabled: true, ready: true, position: 7200, duration: 7200))
        XCTAssertFalse(fresh.atEnd(enabled: true, ready: true, position: 7200, duration: 7200))
    }

    func testLockedHiddenAndModalControlsDoNotCaptureStaleTargets() throws {
        let model = player()
        let m = NuvioPlayerMetrics(sizes[1])
        model.hitAreas = model.transport(m).frames.merging(m.toolbar(locked: false)) { first, _ in first }
        let play = try XCTUnwrap(model.hitAreas[.playPause])
        let lock = try XCTUnwrap(model.hitAreas[.lock])
        let button = CGPoint(x: play.midX, y: play.midY)
        let unlock = CGPoint(x: lock.midX, y: lock.midY)
        model.locked = true
        XCTAssertTrue(model.hits(unlock))
        XCTAssertFalse(model.hits(button))
        XCTAssertEqual(m.toolbar(locked: true), [.lock: lock])
        model.locked = false
        model.setChapters(true)
        XCTAssertTrue(model.hits(.zero))
        model.receive(.init(name: "user-data/fastio-desktop-sheet", value: "1"))
        XCTAssertFalse(model.chaptersShowing)
        XCTAssertFalse(model.hits(button))
        model.receive(.init(name: "user-data/fastio-desktop-sheet", value: "0"))
        model.menuAction = .subtitles
        XCTAssertFalse(model.hits(button))
        model.menuAction = nil
        model.receive(.init(name: "user-data/fastio-osc-visible", value: false))
        XCTAssertFalse(model.hits(button))
        model.receive(.init(name: "user-data/fastio-osc-visible", value: true))
        XCTAssertTrue(model.hits(button))
        model.teardown()
        XCTAssertFalse(model.hits(button))
        XCTAssertTrue(model.hitAreas.isEmpty)
    }

    func testVolumeStateBoostAndTimelinePreviewUseTheObservedValues() throws {
        let model = player()
        defer { model.teardown() }
        for (x, expected) in [(-10.0, 0.0), (6, 0), (56, 100), (106, 200), (150, 200)] {
            XCTAssertEqual(NuvioTransportLayout.volume(at: CGFloat(x), width: 112), expected)
        }
        model.receive(.init(name: "volume", value: 125.0))
        model.receive(.init(name: "mute", value: true))
        model.receive(.init(name: "fullscreen", value: true))
        XCTAssertTrue(model.fullscreen)
        model.receive(.init(name: "speed", value: 1.25))
        model.receive(.init(name: "speed", value: 0.0))
        XCTAssertEqual(model.speed, 1.25)
        XCTAssertEqual(model.volume, 125)
        XCTAssertTrue(model.muted)
        model.receive(.init(name: "volume", value: Double.nan))
        XCTAssertEqual(model.volume, 125)
        model.receive(.init(name: "volume", value: 900.0))
        XCTAssertEqual(model.volume, 200)
        model.receive(.init(name: "volume", value: -50.0))
        XCTAssertEqual(model.volume, 0)
        for size in sizes {
            let m = NuvioPlayerMetrics(size)
            let left = try XCTUnwrap(NuvioPlayerRail("10|100|1|0|0|0|0|1|5"))
            let right = try XCTUnwrap(NuvioPlayerRail("10|100|1|0|0|0|0|1|98"))
            XCTAssertEqual(left.seconds, 10)
            XCTAssertEqual(left.previewTime, 5)
            XCTAssertGreaterThan(m.previewLift(left), 0)
            XCTAssertEqual(m.previewLift(right), 0)
        }
    }

    func testBadgeInputsPreferLiveTracksAndRejectPrivateSourceText() {
        let model = player(filename: "North.Coast.2160p.BluRay.HEVC.Atmos.mkv")
        defer { model.teardown() }
        model.receive(.init(name: "width", value: 1920.0))
        model.receive(.init(name: "height", value: 1080.0))
        model.receive(.init(name: "video-format", value: "h264"))
        model.receive(.init(name: "audio-codec-name", value: "aac"))
        model.receive(.init(name: "audio-params/hr-channels", value: "5.1"))
        XCTAssertEqual(model.technicalText, "1080p 1920x1080 h264 aac 5.1")
        XCTAssertEqual(model.badgeMetadata, ["North.Coast.2160p.BluRay.HEVC.Atmos.mkv"])
        let tracks = DetailSourceFacts(Stream(title: model.technicalText))
        let release = DetailSourceFacts(Stream(title: model.badgeMetadata.joined(separator: " ")))
        let badges = NuvioStreamDisplay().badges(for: tracks, fallback: release)
        XCTAssertEqual(badges, ["1080p", "Blu-ray", "AVC", "AAC 5.1"])
        let privateSource = player(filename: "https://example.invalid/release?signature=hidden")
        defer { privateSource.teardown() }
        privateSource.receive(.init(name: "audio-codec-name", value: "/private/path"))
        privateSource.receive(.init(name: "height", value: Double.infinity))
        XCTAssertTrue(privateSource.technicalText.isEmpty)
        XCTAssertTrue(privateSource.badgeMetadata.isEmpty)
    }

    func testTitleAndReleaseMetadataBelongToThePlayingEpisode() {
        let item = MediaItem(id: "coast", type: .series, name: "North Coast", releaseInfo: "WEB-DL HDR10")
        let episode = Video(id: "coast:1:2", title: "Harbour lights", season: 1, episode: 2, overview: "The tide turns.")
        var identity = PlaybackIdentity(itemID: "coast", mediaType: .series, title: "Fallback",
                                        season: 1, episode: 2, resumeSeconds: 0)
        identity.displayDetails = NuvioPlaybackDetails(item: item, episode: episode, provider: "Local")
        @MainActor func make(_ identity: PlaybackIdentity) -> NuvioPlaybackModel {
            NuvioPlaybackModel(identity: identity, session: UUID(), prefs: PlayerInterfacePreferences(),
                               timer: PlayerSleepTimer(), sizing: .fit, player: nil)
        }
        let playing = make(identity)
        defer { playing.teardown() }
        XCTAssertEqual(playing.title, item.name)
        XCTAssertEqual(playing.episodeTitle, episode.title)
        XCTAssertEqual(playing.overview, episode.overview)
        XCTAssertEqual(playing.badgeMetadata, ["WEB-DL HDR10"])
        identity.episode = 3
        let later = make(identity)
        defer { later.teardown() }
        XCTAssertEqual(later.title, "Fallback")
        XCTAssertNil(later.episodeTitle)
        XCTAssertTrue(later.badgeMetadata.isEmpty)
    }
}
