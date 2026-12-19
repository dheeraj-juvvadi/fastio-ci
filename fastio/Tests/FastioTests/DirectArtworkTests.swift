import CoreGraphics
import Foundation
import XCTest
@testable import Fastio

final class DirectArtworkTests: XCTestCase {
    private let url = URL(string: "https://art.invalid/first.png")!
    private let size = CGSize(width: 160, height: 90)

    private func context(width: Int = 160, height: Int = 90) throws -> CGContext {
        try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                               bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    }

    private func picture() throws -> CGImage {
        let canvas = try context()
        canvas.setFillColor(CGColor(red: 0.8, green: 0.2, blue: 0.1, alpha: 1))
        canvas.fill(CGRect(origin: .zero, size: size))
        return try XCTUnwrap(canvas.makeImage())
    }

    func testOnlySameProfileAndModeCanKeepOutgoingArtDuringADissolve() throws {
        let original = try XCTUnwrap(DirectArtworkRequest(url, revision: 9))
        let next = try XCTUnwrap(DirectArtworkRequest(URL(string: "https://art.invalid/second.png"), revision: 9))
        let anotherProfile = try XCTUnwrap(DirectArtworkRequest(url, revision: 10))
        let privateRead = try XCTUnwrap(DirectArtworkRequest(url, revision: 9, diskOnly: true))
        XCTAssertNil(DirectArtworkRequest(nil, revision: 9))
        XCTAssertNil(DirectArtworkRequest(url, revision: nil))
        XCTAssertNotEqual(original, next)
        XCTAssertNotEqual(original, anotherProfile)
        XCTAssertNotEqual(original, privateRead)
        XCTAssertTrue(original.canDissolve(into: next))
        XCTAssertFalse(original.canDissolve(into: anotherProfile))
        XCTAssertFalse(original.canDissolve(into: privateRead))
        XCTAssertFalse(original.canDissolve(into: nil))
    }

    func testWeakCompositionIndexLetsLastCardReleaseItsPixels() throws {
        let source = try XCTUnwrap(DirectArtworkRequest(url, revision: 0))
        var index = PosterSpreadIndex()
        weak var witness: CGImage?
        try autoreleasepool {
            let image = try picture()
            witness = image
            index.remember(image, for: source, size: size)
            XCTAssertTrue(index.image(for: source, size: size) === image)
        }
        XCTAssertNil(witness)
        XCTAssertNil(index.image(for: source, size: size))
    }

    func testCompositionLookupPreservesPixelSizeAndProfileWithBoundedKeys() throws {
        let source = try XCTUnwrap(DirectArtworkRequest(url, revision: 2))
        let next = try XCTUnwrap(DirectArtworkRequest(url, revision: 3))
        let otherSize = CGSize(width: 320, height: 180)
        let image = try picture()
        var index = PosterSpreadIndex(capacity: 1)
        index.remember(image, for: source, size: size)
        XCTAssertNil(index.image(for: next, size: size))
        XCTAssertNil(index.image(for: source, size: otherSize))
        index.remember(image, for: source, size: otherSize)
        XCTAssertNil(index.image(for: source, size: size))
        XCTAssertTrue(index.image(for: source, size: otherSize) === image)
        index.remember(image, for: next, size: size)
        XCTAssertNil(index.image(for: source, size: otherSize))
        XCTAssertTrue(index.image(for: next, size: size) === image)
    }

    func testPaddedLogoCopiesOnlyVisibleRowsWithoutFlippingOrResampling() throws {
        let canvas = try context(width: 512, height: 256)
        canvas.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        canvas.fill(CGRect(x: 11, y: 29, width: 48, height: 12))
        canvas.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        canvas.fill(CGRect(x: 25, y: 41, width: 34, height: 8))
        let original = try XCTUnwrap(canvas.makeImage())
        let prepared = try XCTUnwrap(TitleLogo.prepare(original))
        let logo = prepared.image
        XCTAssertEqual(logo.width, 48)
        XCTAssertEqual(logo.height, 20)
        XCTAssertEqual(logo.bytesPerRow, 48 * 4)
        let restored = try context(width: 512, height: 256)
        restored.draw(logo, in: CGRect(x: 11, y: 29, width: 48, height: 20))
        let bytes = canvas.bytesPerRow * canvas.height
        let before = Data(bytes: try XCTUnwrap(canvas.data), count: bytes)
        let after = Data(bytes: try XCTUnwrap(restored.data), count: bytes)
        XCTAssertEqual(before, after)
    }

    func testCancelledImageWorkDoesNotPublishALogoOrPoster() async throws {
        let source = CGImageBox(try picture())
        let result = await Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            let logo = TitleLogo.prepare(source.image)
            let spread = PosterSpread.compose(source.image, size: CGSize(width: 160, height: 90))
            return logo == nil && spread == nil
        }.value
        XCTAssertTrue(result)
    }

    func testInvalidCompositionBoundsAreRejectedBeforeAllocating() throws {
        let image = try picture()
        for width in [CGFloat.nan, .infinity, -2, 0, 4097] {
            XCTAssertNil(PosterSpread.compose(image, size: CGSize(width: width, height: 90)))
        }
    }
}
