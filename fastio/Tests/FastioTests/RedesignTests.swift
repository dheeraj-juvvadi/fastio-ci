import XCTest
import SwiftUI
import CoreGraphics
@testable import Fastio

final class RedesignTests: XCTestCase {
    private func context(_ width: Int, _ height: Int) throws -> CGContext {
        try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    }

    private func pixels(_ image: CGImage) throws -> [UInt8] {
        let copy = try context(image.width, image.height)
        copy.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let count = image.width * image.height * 4
        return Array(UnsafeRawBufferPointer(start: try XCTUnwrap(copy.data), count: count))
    }

    // MARK: Title logo

    func testLogoPaddingIsTrimmedSoLettersAlignWithTheCopy() throws {
        let canvas = try context(400, 200)
        canvas.setFillColor(CGColor(red: 1, green: 0.6, blue: 0.2, alpha: 1))
        canvas.fill(CGRect(x: 90, y: 60, width: 220, height: 40))
        let logo = try XCTUnwrap(TitleLogo.prepare(try XCTUnwrap(canvas.makeImage())))
        XCTAssertEqual(logo.image.width, 220)
        XCTAssertEqual(logo.image.height, 40)
        XCTAssertFalse(logo.isDark)
    }

    func testNearBlackLogoIsRedrawnInInkButAPictureIsNot() throws {
        let mark = try context(200, 100)
        mark.setFillColor(CGColor(red: 0.03, green: 0.03, blue: 0.03, alpha: 1))
        mark.fill(CGRect(x: 0, y: 0, width: 200, height: 12))
        mark.fill(CGRect(x: 0, y: 80, width: 200, height: 12))
        XCTAssertTrue(try XCTUnwrap(TitleLogo.prepare(try XCTUnwrap(mark.makeImage()))).isDark)

        let picture = try context(200, 100)
        picture.setFillColor(CGColor(red: 0.03, green: 0.03, blue: 0.03, alpha: 1))
        picture.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
        XCTAssertFalse(try XCTUnwrap(TitleLogo.prepare(try XCTUnwrap(picture.makeImage()))).isDark)
        XCTAssertNil(TitleLogo.prepare(try XCTUnwrap(try context(50, 50).makeImage())))
    }

    func testLogoAlwaysFitsItsBox() {
        let box = CGSize(width: 420, height: 130)
        for size in [CGSize(width: 2000, height: 100), CGSize(width: 100, height: 900), CGSize(width: 300, height: 300)] {
            let fitted = TitleLogo.fit(size, in: box)
            XCTAssertLessThanOrEqual(fitted.width, box.width + 0.01)
            XCTAssertLessThanOrEqual(fitted.height, box.height + 0.01)
            XCTAssertEqual(fitted.width / fitted.height, size.width / size.height, accuracy: 0.01)
        }
        XCTAssertEqual(TitleLogo.fit(.zero, in: box), .zero)
    }

    // MARK: Poster spread

    func testPosterSpreadFillsEveryPixelOfTheCard() throws {
        let poster = try context(200, 300)
        poster.setFillColor(CGColor(red: 0.8, green: 0.3, blue: 0.2, alpha: 1))
        poster.fill(CGRect(x: 0, y: 0, width: 200, height: 300))
        let size = CGSize(width: 656, height: 370)
        let card = try XCTUnwrap(PosterSpread.compose(try XCTUnwrap(poster.makeImage()), size: size))
        XCTAssertEqual(card.width, 656)
        XCTAssertEqual(card.height, 370)
        let bytes = try pixels(card)
        for y in stride(from: 0, to: 370, by: 23) {
            for x in [0, 1, 160, 275, 328, 500, 655] {
                let i = (y * 656 + x) * 4
                XCTAssertEqual(bytes[i + 3], 255, "transparent at \(x),\(y)")
                XCTAssertGreaterThan(Int(bytes[i]), Int(bytes[i + 2]) + 40, "bar at \(x),\(y)")
            }
        }
        XCTAssertNil(PosterSpread.compose(try XCTUnwrap(poster.makeImage()), size: .zero))
    }

    func testPosterSpreadHandlesPostersShorterThanTheCard() throws {
        let wide = try context(400, 100)
        wide.setFillColor(CGColor(red: 0.2, green: 0.7, blue: 0.3, alpha: 1))
        wide.fill(CGRect(x: 0, y: 0, width: 400, height: 100))
        let card = try XCTUnwrap(PosterSpread.compose(try XCTUnwrap(wide.makeImage()), size: CGSize(width: 656, height: 370)))
        let bytes = try pixels(card)
        XCTAssertEqual(bytes[3], 255)
        XCTAssertEqual(bytes[(369 * 656 + 655) * 4 + 3], 255)
    }

    // MARK: Trailers

    func testOfficialTrailerLeadsTheRow() {
        func video(_ id: String, _ type: String, official: Bool = true) -> MetaTrailer {
            MetaTrailer(id: id, key: id, name: id, site: "YouTube", type: type, isOfficial: official)
        }
        let ranked = MetaTrailer.ranked([
            video("hype", "Featurette"), video("intro", "Featurette"), video("fan", "Trailer", official: false),
            video("main", "Trailer"), video("second", "Trailer"), video("tease", "Teaser"), video("odd", "Bloopers")])
        XCTAssertEqual(ranked.map(\.id), ["main", "second", "fan", "tease", "hype", "intro", "odd"])
        XCTAssertTrue(MetaTrailer.ranked([]).isEmpty)
    }

    // MARK: Layout

    func testRailTileNeverLeavesTheRail() {
        XCTAssertLessThanOrEqual(RailMetrics.tile.width, RailMetrics.width)
        XCTAssertLessThanOrEqual(RailMetrics.tile.height, RailMetrics.slot)
        XCTAssertLessThan(RailMetrics.disc * 1.08, RailMetrics.slot)
        // Mark, all visible destinations, settings and profile in the smallest window.
        let used = 52 + 30 + 16 + RailMetrics.slot(forHeight: 680) * CGFloat(AppTab.railOrder.count + 2) + 16 + 18
        XCTAssertLessThanOrEqual(used, 680)
    }

    func testEveryRailCaptionFitsItsTile() {
        let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        for tab in AppTab.allCases {
            let caption = tab == .party ? "Party" : tab.title
            let width = (caption as NSString).size(withAttributes: [.font: font]).width
            XCTAssertLessThanOrEqual(width, RailMetrics.tile.width - 4, caption)
        }
    }

    func testHeroLeavesTheFirstRowInViewAtEverySupportedHeight() {
        for viewport in stride(from: CGFloat(680), through: 1400, by: 40) {
            let hero = HeroMetrics.height(viewport: viewport)
            XCTAssertGreaterThanOrEqual(hero, 450)
            XCTAssertGreaterThanOrEqual(viewport - hero, 220)
        }
    }

    // MARK: Art flight

    @MainActor
    func testFlightNeedsTheRaisedCardAndHonoursReduceMotion() throws {
        let flight = ArtFlight()
        flight.viewport = CGSize(width: 1440, height: 900)
        let source = ArtFlight.Source(itemID: "a", url: URL(string: "https://example.invalid/a.jpg"))
        let rect = CGRect(x: 100, y: 700, width: 328, height: 185)

        flight.open("a", reduceMotion: false)
        XCTAssertNil(flight.trip)
        flight.report(source, rect: rect)
        flight.open("b", reduceMotion: false)
        XCTAssertNil(flight.trip)
        flight.open("a", reduceMotion: true)
        XCTAssertNil(flight.trip)
        flight.close("a", reduceMotion: false)
        XCTAssertNil(flight.trip)

        flight.open("a", reduceMotion: false)
        let out = try XCTUnwrap(flight.trip)
        XCTAssertFalse(out.returning)
        flight.finish(out.id)
        XCTAssertNil(flight.trip)
        flight.close("a", reduceMotion: false)
        XCTAssertEqual(flight.trip?.returning, true)
        XCTAssertEqual(flight.trip?.from, rect)
    }

    @MainActor
    func testFlightIgnoresRetractedCardsAndResizedWindows() {
        let flight = ArtFlight()
        flight.viewport = CGSize(width: 1440, height: 900)
        let source = ArtFlight.Source(itemID: "a", url: URL(string: "https://example.invalid/a.jpg"))
        flight.report(source, rect: CGRect(x: 0, y: 0, width: 100, height: 100))
        flight.retract(source)
        flight.open("a", reduceMotion: false)
        XCTAssertNil(flight.trip)

        flight.report(source, rect: CGRect(x: 0, y: 0, width: 100, height: 100))
        flight.open("a", reduceMotion: false)
        if let trip = flight.trip { flight.finish(trip.id) }
        flight.viewport = CGSize(width: 1100, height: 900)
        flight.close("a", reduceMotion: false)
        XCTAssertNil(flight.trip)
    }
}

final class SettingsNavigationTests: XCTestCase {
    /// Every page is reachable from the list, and lives under the category the
    /// rest of the app thinks it belongs to.
    func testEverySettingsPageIsListedOnceUnderItsOwnCategory() {
        var listed: [SettingsRoute] = []
        for category in SettingsCategory.allCases {
            listed.append(category.route)
            for child in category.children {
                XCTAssertEqual(child.category, category, child.title)
                listed.append(child)
            }
        }
        XCTAssertEqual(Set(listed).count, listed.count)
        for page in SettingsRoute.agentPages { XCTAssertTrue(listed.contains(page.route), page.name) }
    }
}
