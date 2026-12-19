import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import Fastio

final class NativeSizeArtworkTests: XCTestCase {
    // Odd dimensions force padding at the end of every destination row.
    private let width = 1291
    private let height = 857

    private func artwork(type: String = "public.png", alpha: Bool = false, imageHeight: Int? = nil,
                         profile: CFString = CGColorSpace.sRGB, orientation: Int = 1) throws -> Data {
        let height = imageHeight ?? self.height
        let space = try XCTUnwrap(CGColorSpace(name: profile))
        let info: CGImageAlphaInfo = alpha ? .premultipliedLast : .noneSkipLast
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: space, bitmapInfo: info.rawValue))
        context.setBlendMode(.copy)
        let w = CGFloat(width), h = CGFloat(height)
        for quadrant in 0..<4 {
            context.setFillColor(red: quadrant == 0 || quadrant == 3 ? 1 : 0,
                                 green: quadrant == 1 || quadrant == 3 ? 1 : 0,
                                 blue: quadrant == 2 ? 1 : 0, alpha: alpha && quadrant == 0 ? 0.5 : 1)
            context.fill(CGRect(x: quadrant % 2 == 0 ? 0 : w / 2,
                                y: quadrant < 2 ? 0 : h / 2, width: w / 2, height: h / 2))
        }
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, type as CFString, 1, nil))
        let properties = [kCGImagePropertyOrientation: orientation] as CFDictionary
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), properties)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func source(_ data: Data) throws -> CGImageSource {
        try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary))
    }

    private func originalThumbnail(_ data: Data, maxPixel: Int) throws -> CGImage {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        return try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source(data), 0, options as CFDictionary))
    }

    private func corners(_ image: CGImage) throws -> [UInt8] {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8,
                                              bytesPerRow: 8, space: space,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: 2, height: 2))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: bytes, count: 16))
    }

    func testFullSizeRGBKeepsProfileOrientationAndPixelsAfterSourceRelease() throws {
        let data = try artwork()
        let image = try autoreleasepool {
            try XCTUnwrap(NativeSizeArtwork.decode(source(data), maxPixel: CGFloat(width)))
        }
        let previous = try originalThumbnail(data, maxPixel: width)
        XCTAssertEqual(image.width, width)
        XCTAssertEqual(image.height, height)
        XCTAssertEqual(image.bytesPerRow % 64, 0)
        XCTAssertEqual(image.alphaInfo, .noneSkipFirst)
        XCTAssertTrue(image.bitmapInfo.contains(.byteOrder32Little))
        XCTAssertTrue(CFEqual(try XCTUnwrap(image.colorSpace), try XCTUnwrap(previous.colorSpace)))
        let pixels = try corners(image)
        XCTAssertEqual(pixels, try corners(previous))
        XCTAssertNotEqual(pixels[0..<4], pixels[8..<12])
        XCTAssertNotEqual(pixels[0..<4], pixels[4..<8])
        let integrated = try XCTUnwrap(ImagePipeline.decodeArtwork(data: data, maxPixel: 2048))
        XCTAssertEqual(try corners(integrated.image), pixels)
        XCTAssertEqual(integrated.cost, integrated.image.bytesPerRow * height)
        XCTAssertNil(integrated.animation)
    }

    func testDownsamplingAndEXIFRotationUseOriginalTransform() throws {
        let data = try artwork()
        XCTAssertNil(NativeSizeArtwork.decode(try source(data), maxPixel: 1100))
        let reduced = try XCTUnwrap(ImagePipeline.decodeArtwork(data: data, maxPixel: 1100)?.image)
        XCTAssertEqual(reduced.width, 1100)
        let rotated = try artwork(type: "public.jpeg", orientation: 6)
        XCTAssertNil(NativeSizeArtwork.decode(try source(rotated), maxPixel: 2048))
        let upright = try XCTUnwrap(ImagePipeline.decodeArtwork(data: rotated, maxPixel: 2048)?.image)
        XCTAssertEqual(upright.width, height)
        XCTAssertEqual(upright.height, width)
        XCTAssertEqual(try corners(upright), try corners(originalThumbnail(rotated, maxPixel: 2048)))
    }

    func testSmallAndOverBudgetImagesStayWithImageIO() throws {
        for imageHeight in [400, 1632] {
            try autoreleasepool {
                let data = try artwork(imageHeight: imageHeight)
                XCTAssertNil(NativeSizeArtwork.decode(try source(data), maxPixel: 2048))
                let fallback = try XCTUnwrap(ImagePipeline.decodeArtwork(data: data, maxPixel: 2048)?.image)
                XCTAssertEqual(fallback.width, width)
                XCTAssertEqual(fallback.height, imageHeight)
            }
        }
    }

    func testAlphaAndWideGamutStayWithImageIO() throws {
        let translucent = try artwork(alpha: true)
        XCTAssertNil(NativeSizeArtwork.decode(try source(translucent), maxPixel: 2048))
        let alpha = try XCTUnwrap(ImagePipeline.decodeArtwork(data: translucent, maxPixel: 2048)?.image)
        let pixels = try corners(alpha)
        XCTAssertEqual(pixels, try corners(originalThumbnail(translucent, maxPixel: 2048)))
        XCTAssertTrue(stride(from: 3, to: pixels.count, by: 4).contains { (126...129).contains(pixels[$0]) })

        let wide = try artwork(profile: CGColorSpace.displayP3)
        XCTAssertNil(NativeSizeArtwork.decode(try source(wide), maxPixel: 2048))
        let p3 = try XCTUnwrap(ImagePipeline.decodeArtwork(data: wide, maxPixel: 2048)?.image)
        XCTAssertTrue(try XCTUnwrap(p3.colorSpace).isWideGamutRGB)
    }
}
