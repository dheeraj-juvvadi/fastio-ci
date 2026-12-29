import XCTest
@testable import Fastio

final class NuvioDestinationTests: XCTestCase {
    func testHiddenStackCannotCoverOtherDestinationsOrChangeClassicRail() {
        var state = NuvioDestinations()
        state.setExpanded(true, on: .home)
        XCTAssertTrue(state.hidesNavigation(on: .home, nuvio: true))
        XCTAssertFalse(state.hidesNavigation(on: .search, nuvio: true))
        XCTAssertFalse(state.hidesNavigation(on: .home, nuvio: false))
        state.setExpanded(true, on: .search)
        state.setExpanded(false, on: .home)
        XCTAssertFalse(state.hidesNavigation(on: .home, nuvio: true))
        XCTAssertTrue(state.hidesNavigation(on: .search, nuvio: true))
        state.setExpanded(false, on: .search)
        XCTAssertEqual(state, NuvioDestinations())
    }

    func testDownloadsBackTargetsThePresentingTabEvenAfterRepeatedActivation() {
        var state = NuvioDestinations()
        XCTAssertTrue(state.hidesNavigation(on: .downloads, nuvio: true))
        XCTAssertFalse(state.hidesNavigation(on: .downloads, nuvio: false))
        XCTAssertTrue(state.hidesNavigation(on: .party, nuvio: true))
        for tab in AppTab.allCases where !tab.isNuvioUtility {
            state.leaving(tab, for: .downloads)
            state.leaving(.downloads, for: .downloads)
            state.leaving(.downloads, for: .party)
            state.leaving(.party, for: .downloads)
            XCTAssertEqual(state.returnTab, tab)
        }
    }
}
