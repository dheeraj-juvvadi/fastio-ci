import AppKit
import SwiftUI
import XCTest
@testable import Fastio

final class NuvioPlaybackFlowTests: XCTestCase {
    func testASSSizesMigrateWithoutChangingOrdinaryCaptions() throws {
        let old = try JSONDecoder().decode(PlaybackSettings.self, from: Data(#"{"subtitleStyle":{"fontSize":135}}"#.utf8))
        XCTAssertNil(old.assSubtitleStyle)
        XCTAssertEqual(old.effectiveASSStyle.fontSize, 135)
        let ass = try XCTUnwrap(SubtitleRendering.applyingSize("1.15|0|0|ass", to: old))
        XCTAssertEqual(ass.assSubtitleStyle?.fontSize, 115)
        XCTAssertEqual(ass.subtitleStyle.fontSize, 135)
        let text = try XCTUnwrap(SubtitleRendering.applyingSize("1.30|0|0", to: ass))
        XCTAssertEqual(text.effectiveASSStyle.fontSize, 115)
        XCTAssertEqual(text.subtitleStyle.fontSize, 130)
        let independent = try XCTUnwrap(SubtitleRendering.applyingSize("1.30|0|0", to: old))
        XCTAssertEqual(independent.effectiveASSStyle.fontSize, 135)
        XCTAssertNil(SubtitleRendering.applyingSize("1.15|0|0|ass", to: ass))
        XCTAssertNil(SubtitleRendering.applyingSize("1e45|0|0|ass", to: ass))
        XCTAssertNil(SubtitleRendering.applyingSize("1.20|0|0|bad", to: ass))
        XCTAssertEqual(try JSONDecoder().decode(PlaybackSettings.self, from: JSONEncoder().encode(text)), text)
    }

    func testProfilesCarryTwoBoundedStylesWithNoOptionNames() {
        var settings = PlaybackSettings()
        settings.subtitleStyle.textColorHex = "red\n|999"
        settings.assSubtitleStyle = SubtitleStyle(fontSize: 125, delaySeconds: 0.75)
        settings.assSubtitleStyle?.customizeASS = true
        settings.assSubtitleStyle?.shadowEnabled = true
        let rows = SubtitleRendering.profiles(settings).split(separator: "\n").map { $0.split(separator: "|") }
        XCTAssertEqual(rows.map(\.count), [10, 10])
        XCTAssertEqual(rows[0][1], "#FFFFFFFF")
        XCTAssertEqual(rows[0][9], "scale")
        XCTAssertEqual(rows[1][9], "force")
        XCTAssertEqual(Double(rows[1][0]), 1.25)
        XCTAssertEqual(Double(rows[1][5]), 2)
        XCTAssertEqual(Double(rows[1][8]), 0.75)
    }
    func testShuffleSpeculationRespectsPickerAndNeverSortsItAgain() throws {
        let all = (1...5).map { (number: Int) in Video(id: "episode\(number)", season: 1, episode: number) }
        let series = MediaItem(id: "series", type: .series, name: "Fixture", videos: all)
        func make(_ episodes: [Video], available: Bool = true) -> NextEpisodePlan? {
            .shuffled(episodes, catalog: all, season: 1, episode: 3, item: series,
                      manifests: [], otherProviders: available)
        }
        XCTAssertNil(make([]))
        XCTAssertNil(make([all[2]]))
        XCTAssertNil(make([all[0]], available: false))
        let plan = try XCTUnwrap(make([all[4], all[1], all[0], all[3]]))
        XCTAssertEqual(plan.episode, 5)
        XCTAssertEqual(plan.following?.episode, 2)
        XCTAssertEqual(plan.following?.previousEpisode, 5)
        XCTAssertEqual(plan.following?.following?.episode, 1)
        XCTAssertEqual(plan.following?.following?.following?.episode, 4)
        XCTAssertNil(plan.following?.following?.following?.following)
        XCTAssertEqual(plan.following?.item.videos, all)
        XCTAssertEqual(plan.video, all[4])
    }

    func testSkipClockFreezesWhileControlsAreVisibleAndFollowsProviderCorrections() throws {
        let first = try XCTUnwrap(NuvioSkipInterval("12|64|Intro"))
        let correction = try XCTUnwrap(NuvioSkipInterval("10|72|OP"))
        let recap = try XCTUnwrap(NuvioSkipInterval("72|96|Recap"))
        var clock = NuvioSkipClock()
        clock.update(interval: first, controls: false, now: 123)
        clock.update(interval: correction, controls: false, now: 126)
        XCTAssertEqual(clock.elapsed, 3)
        clock.update(interval: correction, controls: true, now: 127)
        clock.update(interval: correction, controls: false, now: 300)
        XCTAssertEqual(clock.elapsed, 4)
        XCTAssertTrue(clock.showing)
        clock.update(interval: correction, controls: false, now: 306)
        XCTAssertFalse(clock.showing)
        XCTAssertNil(clock.take())
        clock.update(interval: correction, controls: true, now: 308)
        XCTAssertEqual(clock.take(), correction.payload)
        XCTAssertNil(clock.take())
        clock.update(interval: first, controls: true, now: 321)
        XCTAssertFalse(clock.showing)
        clock.update(interval: recap, controls: false, now: 322)
        XCTAssertEqual(clock.elapsed, 0)
        XCTAssertTrue(clock.showing)
        clock.update(interval: nil, controls: false, now: 326)
        XCTAssertNil(clock.take())
        XCTAssertNil(clock.started)
        XCTAssertNil(clock.interval)
    }

    @MainActor func testSkipIgnoresBadRangesAndStopsWithSession() {
        for value in ["", "12|10|Intro", "-1|1|Outro", "nan|12|Intro", "12|inf|Outro", "12|14||", "12|14|"] {
            XCTAssertNil(NuvioSkipInterval(value))
        }
        let model = Self.fixture()
        model.receive(.init(name: "user-data/fastio-skip-available", value: "1"))
        model.receive(.init(name: "user-data/fastio-skip-prompt", value: "15|90|Recap"))
        XCTAssertTrue(model.skip.available && model.skip.clock.showing)
        XCTAssertNil(model.skip.clock.started)
        model.skip.setFloating(true)
        XCTAssertNotNil(model.skip.clock.started)
        model.skip.setFloating(false)
        XCTAssertNil(model.skip.clock.started)
        model.receive(.init(name: "user-data/fastio-osc-visible", value: false))
        XCTAssertNotNil(model.skip.clock.started)
        model.teardown()
        model.receive(.init(name: "user-data/fastio-skip-prompt", value: "90|110|Intro"))
        XCTAssertFalse(model.skip.available || model.skip.clock.showing)
        XCTAssertNil(model.skip.clock.started)
    }

    @MainActor private static func fixture() -> NuvioPlaybackModel {
        let model = NuvioPlaybackModel(identity: PlaybackIdentity(itemID: "test-title", mediaType: .series, title: "North Coast",
            season: 1, episode: 2, resumeSeconds: 0), session: UUID(), prefs: PlayerInterfacePreferences(),
            timer: PlayerSleepTimer(), sizing: .fit, player: nil)
        model.receive(.init(name: "user-data/fastio-rail", value: "1412|3200|0|0|0|0|0|1"))
        model.position = 1412
        model.buffered = 78
        model.metadata = MediaItem(id: "test-title", type: .series, name: "North Coast",
                                   description: "A family returns to the harbour where they grew up, just before the first storm of the year.")
        model.chapters = [.init(time: 0, title: "The crossing"), .init(time: 1027, title: "Harbour lights"),
                          .init(time: 2603, title: "The return")]
        return model
    }

    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        override func constrainFrameRect(_ rect: NSRect, to screen: NSScreen?) -> NSRect { rect }
    }

    @MainActor func testOffscreenControlsMatchVideoAndPreserveHitTargets() async throws {
        guard let path = ProcessInfo.processInfo.environment["FASTIO_ARTWORK_CAPTURES"] else {
            throw XCTSkip("Needs isolated capture directory and WindowServer")
        }
        _ = NSApplication.shared
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for size in [CGSize(width: 1440, height: 900), CGSize(width: 1024, height: 680), CGSize(width: 720, height: 480)] {
            let model = Self.fixture()
            defer { model.teardown() }
            let rect = NSRect(origin: CGPoint(x: -30_000, y: -30_000), size: size)
            let panel = Panel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            defer { panel.orderOut(nil); panel.contentView = nil; panel.close() }
            let host = NSHostingView(rootView: ZStack {
                LinearGradient(colors: [Color(red: 0.28, green: 0.36, blue: 0.45), Color(white: 0.15)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                NuvioPlayerControls(model: model)
                NuvioSkipButton(model: model)
            }.frame(width: size.width, height: size.height).environment(\.colorScheme, .dark))
            panel.contentView = host
            panel.setFrame(rect, display: false)
            try XCTSkipIf(NSScreen.screens.contains { $0.frame.intersects(panel.frame) })
            panel.orderBack(nil)
            func capture(_ variant: String) async throws {
                try await Task.sleep(for: .milliseconds(360))
                host.layoutSubtreeIfNeeded()
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: image)
                let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                try png.write(to: directory.appendingPathComponent("player-\(Int(size.width))-\(variant).png"))
            }
            try await capture("main")
            let metrics = NuvioPlayerMetrics(size)
            let layout = model.transport(metrics)
            let play = try XCTUnwrap(model.hitAreas[.playPause])
            XCTAssertEqual(play.minX, metrics.inset + layout.padding, accuracy: 1)
            XCTAssertEqual(play.midY, size.height - metrics.bottom - metrics.barHeight / 2, accuracy: 1)
            XCTAssertGreaterThan(play.minY, metrics.seekTarget.maxY)
            XCTAssertTrue(model.hits(CGPoint(x: play.midX, y: play.midY)))
            XCTAssertFalse(model.hits(CGPoint(x: size.width / 2, y: metrics.centerY)))
            // With this fixture, 1024 points keeps Sources but moves both skips
            // to More. At 720 points Sources moves there too.
            for action in [NuvioPlayerAction.backward, .forward, .sources] {
                let direct = action == .sources ? size.width >= 1024 : size.width == 1440
                XCTAssertEqual(layout.direct.contains(action), direct, "\(action) in \(size)")
                XCTAssertEqual(layout.overflow.contains(action), !direct, "\(action) in \(size)")
                XCTAssertEqual(model.hitAreas[action] != nil, direct, "\(action) in \(size)")
            }
            let commands = layout.direct.filter { $0 != .playPause } + [.close, .lock, .pip, .fullscreen, .more, .runtime, .mute, .volume]
            XCTAssertTrue(commands.contains(.subtitles) && commands.contains(.audio))
            for action in commands {
                let box = try XCTUnwrap(model.hitAreas[action], "\(action) in \(size)")
                XCTAssertTrue(host.bounds.insetBy(dx: -1, dy: -1).contains(box), "\(action) \(box)")
                XCTAssertFalse(box.intersects(play))
                XCTAssertTrue(model.hits(CGPoint(x: box.midX, y: box.midY)))
            }
            XCTAssertFalse(model.hits(CGPoint(x: size.width / 2, y: metrics.railY)))
            model.rail = NuvioPlayerRail("1412|3200|0|0|0|1|0|1")
            model.skip.update(NuvioSkipInterval("1300|1479|Intro"))
            try await capture("skip")
            XCTAssertGreaterThan(model.skip.hitArea.width, 60)
            XCTAssertLessThan(model.skip.hitArea.maxY, metrics.railY)
            model.skip.update(nil)
            model.pauseCard = true
            try await capture("paused")
            XCTAssertFalse(model.hits(CGPoint(x: play.midX, y: play.midY)))
            model.pauseCard = false
            model.chaptersShowing = true
            try await capture("chapters")
            XCTAssertTrue(model.hits(.zero))
        }
    }
}
