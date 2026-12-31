import Foundation
import SwiftUI
import XCTest
@testable import Fastio

final class NuvioPlayerControlTests: XCTestCase {
    func testNativeAndOSCUseTheSameRailOnRetina() throws {
        for size in [CGSize(width: 700, height: 440), CGSize(width: 1024, height: 680),
                     CGSize(width: 1440, height: 900), CGSize(width: 1920, height: 1080)] {
            let m = NuvioPlayerMetrics(size)
            let coordinates = m.fractions.split(separator: "|").compactMap { Double($0) }
            XCTAssertEqual(coordinates.count, 3)
            XCTAssertEqual(coordinates[0] * size.width * 2, 2 * m.inset, accuracy: 0.001)
            XCTAssertEqual(coordinates[1] * size.height * 2, 2 * m.railY, accuracy: 0.001)
            XCTAssertEqual(m.railWidth + m.inset * 2, size.width, accuracy: 0.001)
            XCTAssertGreaterThan(m.railY - m.centerY, 100)
            XCTAssertGreaterThan(m.centerOffset, m.icon + m.playPadding + m.sidePadding)
        }
    }

    func testClockAndPlaybackCyclesUseDesktopValues() {
        XCTAssertEqual(NuvioPlayerMetrics.clock(0), "00:00")
        XCTAssertEqual(NuvioPlayerMetrics.clock(3599.99), "59:59")
        XCTAssertEqual(NuvioPlayerMetrics.clock(3661), "1:01:01")
        XCTAssertEqual(NuvioPlayerMetrics.clock(.infinity), "00:00")
        XCTAssertEqual(NuvioPlayerMetrics.runtime(position: 2, duration: 80, remaining: true), "−01:18")
        XCTAssertEqual(NuvioPlayerMetrics.runtime(position: 10, duration: 80, remaining: false), "00:10 / 01:20")
        XCTAssertEqual([1, 1.25, 1.5, 2].map(NuvioPlayerMetrics.nextSpeed), [1.25, 1.5, 2, 1])
        XCTAssertEqual([VideoSizing.fit, .zoom, .stretch].map(NuvioPlayerMetrics.nextSizing), [.zoom, .stretch, .fit])
    }

    func testChaptersUseAbsoluteSeekAndSortInvalidTimestampsOut() {
        let list = NuvioPlayerChapter.load(#"[{"time":123},{"time":-1},{"time":20,"title":"Part Two"}]"#)
        XCTAssertEqual(list.count, 2)
        XCTAssertNil(NuvioPlayerChapter.index(in: list, position: 0))
        XCTAssertEqual(NuvioPlayerChapter.index(in: list, position: 20), 0)
        XCTAssertEqual(NuvioPlayerChapter.index(in: list, position: 123), 1)
        XCTAssertEqual(NuvioPlayerChapter.index(in: list, position: 1000), 1)
        XCTAssertEqual(NuvioPlayerChapter.load("{}"), [])
    }

    func testGuideUsesVotesAndOnlyRecognisedTitleIDs() {
        let data = Data(#"{"parentsGuide":[{"category":"profanity","severityBreakdowns":[{"severityLevel":"Mild","voteCount":5}]},{"category":"VIOLENCE","severityBreakdowns":[{"severityLevel":"none","voteCount":3},{"severityLevel":"Severe","voteCount":4}]},{"category":"ALCOHOL_DRUGS","severityBreakdowns":[{"severityLevel":"mild","voteCount":5},{"severityLevel":"none","voteCount":5}]}]}"#.utf8)
        XCTAssertEqual(NuvioWarning.parse(data).map(\.severity), ["Severe", "Mild"])
        XCTAssertEqual(NuvioWarning.imdb("tt0012345:2:1"), "tt0012345")
        XCTAssertNil(NuvioWarning.imdb("tt0012345/other"))
        XCTAssertNil(NuvioWarning.imdb("https://example.invalid/tt0012345"))
        XCTAssertNil(NuvioWarning.imdb("tmdb:12"))
    }

    func testRailRejectsInvalidSecondsAndReportsPanelState() throws {
        XCTAssertNil(NuvioPlayerRail("nan|90|1|0|0|0|0|0"))
        XCTAssertNil(NuvioPlayerRail("8|-1|0|0|0|1|0|0"))
        let state = try XCTUnwrap(NuvioPlayerRail("104|90|1|1|1|1|0|1"))
        XCTAssertEqual(state.seconds, 90)
        XCTAssertTrue(state.hovering && state.dragging && state.panel && state.skipping && state.hasNext)
        XCTAssertFalse(state.holding)
    }

    func testPlayerGlyphsResolveInsidePackagedAppResources() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: root) }
        let base = root.appendingPathComponent("Fastio.app/Contents/Resources")
        let resources = base.appendingPathComponent("fastio_Fastio.bundle/Contents/Resources")
        let controller = resources.appendingPathComponent("Controller")
        try files.createDirectory(at: controller, withIntermediateDirectories: true)
        let play = controller.appendingPathComponent("ic_player_play.svg")
        let pause = resources.appendingPathComponent("ic_player_pause.svg")
        let svg = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="1" height="1"/>"#.utf8)
        try svg.write(to: play)
        try svg.write(to: resources.appendingPathComponent(play.lastPathComponent))
        try svg.write(to: pause)

        func glyph(_ name: String, in bases: [URL]) -> URL? {
            FontRegistrar.bundledResourceURL("ic_player_" + name, ext: "svg",
                                             subdirectory: "Controller", searchBases: bases)
        }
        XCTAssertEqual(glyph("play", in: [base])?.resolvingSymlinksInPath(), play.resolvingSymlinksInPath())
        XCTAssertEqual(glyph("pause", in: [base])?.resolvingSymlinksInPath(), pause.resolvingSymlinksInPath())
        XCTAssertNil(glyph("episodes", in: [base]))
        XCTAssertNil(glyph("play", in: []))
    }

    @MainActor func testControlsUseActualSourceGlyphs() {
        let expected: Set<String> = ["play", "pause", "audio_filled", "subtitles", "episodes", "source", "aspect_ratio"]
        let controller = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Fastio/Resources/Controller")
        let hasGlyphAssets = expected.contains { name in
            let resource = "ic_player_" + name
            return FileManager.default.fileExists(atPath: controller.appendingPathComponent(resource + ".svg").path) ||
                FontRegistrar.bundledResourceURL(resource, ext: "svg", subdirectory: "Controller") != nil
        }
        if hasGlyphAssets {
            XCTAssertEqual(Set(NuvioPlayerGlyph.images.keys), expected)
        } else {
            XCTAssertTrue(NuvioPlayerGlyph.images.isEmpty)
            XCTAssertEqual(NuvioPlayerGlyph.image("play", fallback: "play.fill"), Image(systemName: "play.fill"))
        }
    }

    @MainActor func testControlsRespectChaptersPreference() {
        var options = PlayerInterfacePreferences()
        options.chaptersEnabled = false
        let model = NuvioPlaybackModel(identity: PlaybackIdentity(itemID: "show", mediaType: .series, title: "Demo",
            season: 1, episode: 2, resumeSeconds: 0), session: UUID(), prefs: options,
            timer: PlayerSleepTimer(), sizing: .fit, player: nil)
        model.receive(.init(name: "user-data/fastio-rail", value: "8|91|0|0|0|0|0|1"))
        model.receive(.init(name: "user-data/fastio-chapters", value: #"[{"time":25,"title":"Chapter"}]"#))
        XCTAssertEqual(Array(model.actions.prefix(5)), [.next, .subtitles, .audio, .sources, .episodes])
        XCTAssertTrue(model.chapters.isEmpty)
        model.teardown()
        model.receive(.init(name: "pause", value: true))
        XCTAssertFalse(model.paused)
    }
}
