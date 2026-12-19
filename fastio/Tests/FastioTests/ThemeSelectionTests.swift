import SwiftUI
import XCTest
@testable import Fastio

final class ThemeSelectionTests: XCTestCase {
    func testPresetKeepsDefaultLampAndExactPalette() {
        for preset in ThemePreset.allCases {
            let applied = Theme.Selection(preset: preset, accents: [])
            XCTAssertEqual(applied.palette, preset.palette)
            XCTAssertEqual(applied.lamp, Color(hex: "F04A2F"))
        }
    }

    func testCustomAccentDoesNotMutateTheSelectedPreset() {
        for colors in [["34AA20"], ["A06332", "773DB7", "E854BA"]] {
            let applied = Theme.Selection(preset: .crimson, accents: colors)
            let gradient = colors.map { Color(hex: $0) }
            XCTAssertEqual(applied.palette.accentGradient, gradient)
            XCTAssertEqual(applied.palette.secondary, gradient[gradient.count / 2])
            XCTAssertEqual(applied.lamp, applied.palette.secondary)
            XCTAssertEqual(applied.palette.secondaryVariant, gradient[0])
            XCTAssertEqual(applied.palette.nativeAccentHex, "#" + colors[colors.count / 2])
            XCTAssertEqual(applied.palette.background, Theme.canvas)
            XCTAssertEqual(Theme.Selection(preset: .crimson, accents: []).palette.nativeAccentHex, "#F04A2F")
        }
    }
}
