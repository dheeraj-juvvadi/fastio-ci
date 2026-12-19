import XCTest
@testable import Fastio

@MainActor
final class PluginTimeoutTests: XCTestCase {
    func testPluginBudgetFitsInsideTheSheetDeadline() {
        XCTAssertGreaterThan(PluginStreamSources.perPluginTimeout, 0)
        XCTAssertLessThanOrEqual(PluginStreamSources.perPluginTimeout, 12)
    }
}
