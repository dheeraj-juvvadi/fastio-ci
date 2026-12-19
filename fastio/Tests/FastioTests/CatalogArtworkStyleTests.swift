import SwiftUI
import XCTest
@testable import Fastio

@MainActor final class CatalogArtworkStyleTests: XCTestCase {
    // 8x8 opaque red, then blue. A 120 ms delay per frame.
    private let fixtures = ["R0lGODlhCAAIAPAAAP8AAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQADAAAACwAAAAACAAIAAACB4SPqcvtXQAAIfkEAAwAAAAsAAAAAAgACACAAAD/AAAAAgeEj6nL7V0AADs=", "UklGRoQAAABXRUJQVlA4WAoAAAACAAAABwAABwAAQU5JTQYAAAD/////AABBTk1GKAAAAAAAAAAAAAcAAAcAAHgAAAJWUDhMDwAAAC8HwAEABxD9j/4HIqL/AQBBTk1GKAAAAAAAAAAAAAcAAAcAAHgAAABWUDhMDwAAAC8HwAEABxDR//4HIqL/AQA="]

    private func rgb(_ image: CGImage) -> [UInt8] {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Array(pixel.prefix(3))
    }

    func testAnimatedGIFAndWebPDecodeDistinctTimedFrames() async throws {
        for fixture in fixtures {
            let bytes = try XCTUnwrap(Data(base64Encoded: fixture))
            let box = try XCTUnwrap(ImagePipeline.decodeArtwork(data: bytes, maxPixel: 32))
            let sequence = try XCTUnwrap(box.animation)
            XCTAssertEqual(sequence.count, 2)
            let first = await sequence.frame(0)
            let second = await sequence.frame(1)
            let a = try XCTUnwrap(first), b = try XCTUnwrap(second)
            XCTAssertNotEqual(rgb(a.0), rgb(b.0))
            XCTAssertEqual(a.1, 0.12, accuracy: 0.03)
            let outside = await sequence.frame(2)
            XCTAssertNil(outside)
        }
    }

    func testPlaybackPolicyAndCancellationStopFrameDelivery() async throws {
        for (permission, tab, scene, reduce) in [(false,true,true,false),(true,false,true,false),
                                                (true,true,false,false),(true,true,true,true)] {
            XCTAssertFalse(CatalogAnimation.canAnimate(permitted: permission, tabActive: tab, sceneActive: scene, reduceMotion: reduce))
        }
        XCTAssertTrue(CatalogAnimation.canAnimate(permitted: true, tabActive: true, sceneActive: true, reduceMotion: false))
        let bytes = try XCTUnwrap(Data(base64Encoded: fixtures[0]))
        let sequence = try XCTUnwrap(ImagePipeline.decodeArtwork(data: bytes, maxPixel: 32)?.animation)
        var draws = 0
        let first = expectation(description: "first animated frame")
        let playing = Task { @MainActor in
            await sequence.play { _ in
                draws += 1
                if draws == 1 { first.fulfill() }
            }
        }
        await fulfillment(of: [first], timeout: 2)
        playing.cancel()
        await playing.value
        let stoppedAt = draws
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(draws, stoppedAt)
    }

    func testDepthIsOptInAndSettingsRoundTripWithIndependentSurfaces() throws {
        var style = PosterCustomization()
        XCTAssertEqual(style.animatedArtwork ?? .always, .always)
        XCTAssertFalse(style.depth.applies(.cast))
        style.animatedArtwork = .hover
        style.cardDepth = CardDepthStyle(enabled: true, edge: 56, sheen: 16, coverage: 50, surfaces: [.resume, .episodes])
        let restored = try JSONDecoder().decode(PosterCustomization.self, from: JSONEncoder().encode(style))
        XCTAssertEqual(restored, style)
        XCTAssertTrue(restored.depth.applies(.resume))
        XCTAssertFalse(restored.depth.applies(.posters))
        XCTAssertEqual(restored.depth.edgeAlpha, 0.56, accuracy: 0.001)
        XCTAssertEqual(restored.depth.midAlpha, 0.3724, accuracy: 0.0001)
        XCTAssertEqual(restored.depth.bottomAlpha, 0.28, accuracy: 0.001)
        XCTAssertEqual(restored.depth.sheenAlpha, 0.16, accuracy: 0.001)
        XCTAssertFalse(CatalogArtworkMode.hover.permits(highlighted: false))
        XCTAssertTrue(CatalogArtworkMode.hover.permits(highlighted: true))
        XCTAssertFalse(CatalogArtworkMode.off.permits(highlighted: true))
    }

    func testDepthPaintChangesNativePixelsOnlyForEnabledSurfaces() throws {
        var style = PosterCustomization()
        style.cardDepth = CardDepthStyle(enabled: true, edge: 80, sheen: 60, coverage: 50, surfaces: [.cast])
        func raster(_ surface: CardDepthSurface, _ style: PosterCustomization) throws -> Data {
            let shape = RoundedRectangle(cornerRadius: 12)
            let view = shape.fill(Color.black).frame(width: 160,height: 100)
                .catalogArtwork(shape, surface: surface, highlighted: true)
                .environment(\.catalogCardStyle, style)
            let image = try XCTUnwrap(ImageRenderer(content: view).cgImage)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let baseline = try raster(.cast, .init())
        XCTAssertNotEqual(try raster(.cast, style), baseline)
        XCTAssertEqual(try raster(.posters, style), baseline)
    }
}
