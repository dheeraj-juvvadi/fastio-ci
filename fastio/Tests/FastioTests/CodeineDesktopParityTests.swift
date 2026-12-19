import XCTest
@testable import Fastio

final class CodeineDesktopParityTests: XCTestCase {
    func testOldAppearanceKeepsLogoAndPlainTextRoundTripsWithoutArtworkRequest() throws {
        var settings = try JSONDecoder().decode(AppearanceSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(settings.titleDisplay, .logo)
        XCTAssertEqual(settings.titleDisplay.artwork("fixture-logo"), "fixture-logo")
        XCTAssertNil(settings.titleDisplay.artwork(nil))
        settings.titleDisplay = .text
        let restored = try JSONDecoder().decode(AppearanceSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(restored.titleDisplay, .text)
        XCTAssertNil(restored.titleDisplay.artwork("fixture-logo"))
    }

    func testTrackpadLocksAxisDropsOppositeRemainderAndResetsAfterIdle() {
        var swipe = PlayerTrackpadSwipe()
        XCTAssertNil(swipe.step(dx: 35, dy: 2, at: 1))
        XCTAssertEqual(swipe.step(dx: 25, dy: 95, at: 1.01), .init(axis: .horizontal, count: 1))
        XCTAssertNil(swipe.step(dx: 45, dy: 0, at: 1.02))
        XCTAssertNil(swipe.step(dx: -35, dy: 0, at: 1.03))
        XCTAssertEqual(swipe.step(dx: -25, dy: 0, at: 1.04), .init(axis: .horizontal, count: -1))
        XCTAssertNil(swipe.step(dx: 4, dy: 60, at: 2))
        XCTAssertEqual(swipe.step(dx: 90, dy: 30, at: 2.01), .init(axis: .vertical, count: 1))
    }

    func testLargeTrackpadEventHasBoundedStepCount() {
        var swipe = PlayerTrackpadSwipe()
        XCTAssertEqual(swipe.step(dx: 600, dy: 0, at: 0), .init(axis: .horizontal, count: 3))
        XCTAssertEqual(swipe.step(dx: 0, dy: -400, at: 1), .init(axis: .vertical, count: -3))
    }
}
