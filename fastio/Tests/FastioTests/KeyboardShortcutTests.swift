import XCTest
@testable import Fastio

@MainActor
final class KeyboardShortcutTests: XCTestCase {
    func testNumberShortcutsFollowContentSections() {
        XCTAssertEqual(AppTab.allCases.compactMap(\.shortcutNumber), [1, 2, 3, 4, 5, 6])
        XCTAssertNil(AppTab.party.shortcutNumber)
        XCTAssertEqual(AppTab.tab(forShortcut: 1), .home)
        XCTAssertEqual(AppTab.tab(forShortcut: 2), .movies)
        XCTAssertEqual(AppTab.tab(forShortcut: 3), .series)
        XCTAssertEqual(AppTab.tab(forShortcut: 4), .library)
        XCTAssertEqual(AppTab.tab(forShortcut: 5), .downloads)
        XCTAssertEqual(AppTab.tab(forShortcut: 6), .stats)
        XCTAssertNil(AppTab.tab(forShortcut: 7))
        XCTAssertNil(AppTab.tab(forShortcut: 0))
        XCTAssertNil(AppTab.tab(forShortcut: 9))
    }

    func testSearchAndSettingsKeepDedicatedShortcuts() {
        XCTAssertNil(AppTab.search.shortcutNumber)
        XCTAssertEqual(AppTab.search.shortcutLabel, "⌘K")
        XCTAssertNil(AppTab.settings.shortcutNumber)
        XCTAssertEqual(AppTab.settings.shortcutLabel, "⌘,")
    }

    func testFocusRequestsAdvanceGeneration() {
        let state = SearchFocusState()
        let start = state.generation
        state.request()
        state.request()
        XCTAssertEqual(state.generation, start + 2)
    }
}
