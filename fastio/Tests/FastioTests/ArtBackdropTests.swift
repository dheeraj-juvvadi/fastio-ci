import XCTest
import SwiftUI
import CoreGraphics
@testable import Fastio

final class ArtBackdropTests: XCTestCase {
    private func image(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
                                             bitsPerComponent: 8, bytesPerRow: width * 4,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        return try XCTUnwrap(context.makeImage())
    }

    func testAmbientWashHasBoundedPixelDimensions() throws {
        for size in [(1600, 900), (1, 100), (100, 1), (1, 1)] {
            let source = try image(width: size.0, height: size.1)
            let ambient = try XCTUnwrap(ArtBackdrop<EmptyView>.makeAmbient(source))
            XCTAssertEqual(ambient.width, 96)
            XCTAssertGreaterThan(ambient.height, 0)
            XCTAssertLessThanOrEqual(ambient.height, 96)
        }
    }

    func testAmbientWashPreservesOpaqueEdges() throws {
        let source = try image(width: 96, height: 54)
        let ambient = try XCTUnwrap(ArtBackdrop<EmptyView>.makeAmbient(source))
        let context = try XCTUnwrap(CGContext(data: nil, width: ambient.width, height: ambient.height,
                                             bitsPerComponent: 8, bytesPerRow: ambient.width * 4,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(ambient, in: CGRect(x: 0, y: 0, width: CGFloat(ambient.width), height: CGFloat(ambient.height)))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        XCTAssertEqual(bytes[3], 255)
        XCTAssertEqual(bytes[(ambient.height * ambient.width - 1) * 4 + 3], 255)
    }
}
