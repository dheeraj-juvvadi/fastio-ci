import XCTest
@testable import Fastio

final class CustomThemeTests: XCTestCase {
    func testSingleAndGradientColorsSurviveSettingsExport() throws {
        for input in [["aabbcc"], ["000000", "89abef", "ffffff"]] {
            var settings = AppearanceSettings()
            settings.themePreset = "custom"
            settings.customAccentColors = input
            let decoded = try JSONDecoder().decode(AppearanceSettings.self, from: JSONEncoder().encode(settings))
            XCTAssertEqual(CustomThemeColors.validated(decoded.customAccentColors ?? []), input.map { $0.uppercased() })
        }
    }

    func testInvalidAndLegacyThemesUsePreset() throws {
        let legacy = try JSONDecoder().decode(AppearanceSettings.self, from: Data("{}".utf8))
        XCTAssertNil(legacy.customAccentColors)
        XCTAssertEqual(legacy.themePreset, "crimson")
        for input in [["fff"], ["112233", "445566"], ["11223Z"], []] {
            XCTAssertTrue(CustomThemeColors.validated(input).isEmpty)
        }
    }
}
