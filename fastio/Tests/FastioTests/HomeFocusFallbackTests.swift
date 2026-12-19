import XCTest
@testable import Fastio

final class HomeFocusFallbackTests: XCTestCase {
    func testHomeFocusIsPreservedWhenTheProfileHasNoStoredValue() {
        XCTAssertTrue(HomePreferences().preservesHomeFocus)
    }

    func testHomeFocusCanBeTurnedOffPerProfile() {
        var preferences = HomePreferences()
        preferences.keepHomeFocused = false
        XCTAssertFalse(preferences.preservesHomeFocus)
        preferences.keepHomeFocused = true
        XCTAssertTrue(preferences.preservesHomeFocus)
    }

    func testHeroFallbackKeepsShelfOrderAndSkipsPrimarySources() {
        let fallback = HomeHeroSourcePlan.fallbackIDs(
            after: ["addon/a/movie/top", "addon/b/series/trending"],
            from: ["addon/a/movie/top", "addon/c/movie/year", "addon/b/series/trending", "addon/d/movie/featured"]
        )
        XCTAssertEqual(fallback, ["addon/c/movie/year", "addon/d/movie/featured"])
    }
}
