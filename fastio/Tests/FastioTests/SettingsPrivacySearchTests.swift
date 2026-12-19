import XCTest
@testable import Fastio

final class SettingsPrivacySearchTests: XCTestCase {
    @MainActor func testPrivacySearchReachesFastioDataInformation() {
        let match = SettingsSearchIndex.results(for: "addon requests").first { $0.id == "fastio-privacy" }
        XCTAssertEqual(match?.route, .privacy)
        XCTAssertEqual(match?.targetTitle, "How Fastio uses data")
    }
}
