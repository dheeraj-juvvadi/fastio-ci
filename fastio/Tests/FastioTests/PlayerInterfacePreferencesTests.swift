import XCTest
@testable import Fastio

/// NuvioDesktop 0.1.44 "Player interface" preferences (`PlaybackInterfaceSettings.kt`).
final class PlayerInterfacePreferencesTests: XCTestCase {
    func testDefaultsMatchNuvioDesktop() {
        let ui = PlaybackSettings().playerInterface
        XCTAssertTrue(ui.showPlayerLoadingStatus)
        XCTAssertTrue(ui.pauseOverlayEnabled)
        XCTAssertTrue(ui.showParentalGuide)
        XCTAssertTrue(ui.holdToSpeedEnabled)
        XCTAssertEqual(ui.holdToSpeedValue, 2)
        XCTAssertTrue(ui.chaptersEnabled, "androidExoChaptersEnabled defaults to isDesktop")
        XCTAssertTrue(ui.chapterTitleEnabled)
        XCTAssertTrue(ui.showsChapterTitle)
        XCTAssertEqual(PlayerInterfacePreferences.holdSpeeds, [1.25, 1.5, 1.75, 2, 2.5, 3])
    }

    func testPlaybackSavedBeforeTheFieldKeepsItsValues() throws {
        var old = PlaybackSettings()
        old.alwaysResume = false
        old.upNext.minutes = 4
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        json.removeValue(forKey: "playerInterface")
        let decoded = try JSONDecoder().decode(PlaybackSettings.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertFalse(decoded.alwaysResume)
        XCTAssertEqual(decoded.upNext.minutes, 4)
        XCTAssertEqual(decoded.playerInterface, PlayerInterfacePreferences())
    }

    func testPartialAndInvalidValuesFallBackOneByOne() throws {
        let data = Data(#"{"pauseOverlayEnabled":false,"holdToSpeedValue":"fast","chaptersEnabled":false,"showParentalGuide":7}"#.utf8)
        let ui = try JSONDecoder().decode(PlayerInterfacePreferences.self, from: data)
        XCTAssertFalse(ui.pauseOverlayEnabled)
        XCTAssertFalse(ui.chaptersEnabled)
        XCTAssertEqual(ui.holdToSpeedValue, 2, "a bad value keeps its default")
        XCTAssertTrue(ui.showParentalGuide)
        XCTAssertTrue(ui.showPlayerLoadingStatus)
        XCTAssertTrue(ui.chapterTitleEnabled)
        XCTAssertFalse(ui.showsChapterTitle, "the title needs chapters")
    }

    func testHoldSpeedSnapsToTheOfferedChoices() throws {
        XCTAssertEqual(PlayerInterfacePreferences.clampHoldSpeed(9), 3)
        XCTAssertEqual(PlayerInterfacePreferences.clampHoldSpeed(0.2), 1.25)
        XCTAssertEqual(PlayerInterfacePreferences.clampHoldSpeed(1.6), 1.5)
        XCTAssertEqual(PlayerInterfacePreferences.clampHoldSpeed(.nan), 2)
        XCTAssertEqual(PlayerInterfacePreferences.clampHoldSpeed(.infinity), 2)
        let data = Data(#"{"holdToSpeedValue":2.4}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(PlayerInterfacePreferences.self, from: data).holdToSpeedValue, 2.5)
    }

    func testRoundTripAndLabels() throws {
        var playback = PlaybackSettings()
        playback.playerInterface.showPlayerLoadingStatus = false
        playback.playerInterface.holdToSpeedValue = 1.75
        playback.playerInterface.chapterTitleEnabled = false
        let decoded = try JSONDecoder().decode(PlaybackSettings.self, from: JSONEncoder().encode(playback))
        XCTAssertEqual(decoded.playerInterface, playback.playerInterface)
        XCTAssertEqual(PlayerInterfacePreferences.holdSpeeds.map(PlayerInterfacePreferences.speedLabel),
                       ["1.25×", "1.5×", "1.75×", "2×", "2.5×", "3×"])
        XCTAssertEqual(PlayerInterfacePreferences.speedLabel(10), "10×")
    }
}
