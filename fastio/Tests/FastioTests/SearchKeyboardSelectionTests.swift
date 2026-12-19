import XCTest
@testable import Fastio

final class SearchKeyboardSelectionTests: XCTestCase {
    func testDownStartsAtFirstAndMovesForward() {
        var selection = SearchKeyboardSelection()
        selection.move(by: 1, count: 3)
        XCTAssertEqual(selection.resolvedIndex(count: 3), 0)
        selection.move(by: 1, count: 3)
        XCTAssertEqual(selection.resolvedIndex(count: 3), 1)
        selection.move(by: 1, count: 3)
        XCTAssertEqual(selection.resolvedIndex(count: 3), 2)
        selection.move(by: 1, count: 3)
        XCTAssertEqual(selection.resolvedIndex(count: 3), 2)
    }

    func testUpFromNoSelectionStartsAtLast() {
        var selection = SearchKeyboardSelection()
        selection.move(by: -1, count: 4)
        XCTAssertEqual(selection.resolvedIndex(count: 4), 3)
        selection.move(by: -1, count: 4)
        XCTAssertEqual(selection.resolvedIndex(count: 4), 2)
        selection.move(by: -1, count: 4)
        selection.move(by: -1, count: 4)
        XCTAssertEqual(selection.resolvedIndex(count: 4), 0)
    }

    func testEmptyTargetsClearTheSelection() {
        var selection = SearchKeyboardSelection()
        selection.move(by: 1, count: 2)
        XCTAssertTrue(selection.hasSelection)
        selection.move(by: 1, count: 0)
        XCTAssertFalse(selection.hasSelection)
        XCTAssertNil(selection.resolvedIndex(count: 0))
    }

    func testShrinkingTargetsClampTheResolvedIndex() {
        var selection = SearchKeyboardSelection()
        selection.move(by: 1, count: 5)
        selection.move(by: 1, count: 5)
        selection.move(by: 1, count: 5)
        selection.move(by: 1, count: 5)
        XCTAssertEqual(selection.resolvedIndex(count: 5), 3)
        XCTAssertEqual(selection.resolvedIndex(count: 2), 1)
    }
}
