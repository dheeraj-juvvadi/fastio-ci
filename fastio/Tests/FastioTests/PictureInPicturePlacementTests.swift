import AppKit
import XCTest
@testable import Fastio

final class PictureInPicturePlacementTests: XCTestCase {
    func testStartsAboveDockOnTheOriginatingDisplay() {
        let display = NSRect(x: -1740, y: 270, width: 1700, height: 940)
        let frame = PictureInPicturePlacement.frame(in: display, aspect: 16.0 / 9)
        XCTAssertEqual(frame.maxX, display.maxX - 24)
        XCTAssertEqual(frame.minY, display.minY + 24)
        XCTAssertEqual(frame.size, NSSize(width: 480, height: 270))
    }

    func testUnpluggedDisplayAndPortraitVideoRemainInsideAvailableScreen() {
        let display = NSRect(x: 0, y: 38, width: 610, height: 468)
        let old = NSRect(x: -2200, y: 450, width: 600, height: 240)
        for ratio in [9.0 / 16, 2.39, 16.0 / 9] {
            let frame = PictureInPicturePlacement.frame(in: display, aspect: ratio, previous: old)
            XCTAssertTrue(display.contains(frame))
            XCTAssertEqual(frame.width / frame.height, ratio, accuracy: 0.0001)
        }
    }
}
