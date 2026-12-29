import AppKit
import XCTest
@testable import Fastio

@MainActor
final class DockIconTests: XCTestCase {
    /// To refresh Fastio.icns, pass FASTIO_ICON_EXPORT pointing to an empty
    /// Fastio.iconset directory, then run iconutil -c icns on the directory.
    func testCompleteMacIconset() async throws {
        let export = ProcessInfo.processInfo.environment["FASTIO_ICON_EXPORT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let export {
            XCTAssertEqual(export.pathExtension, "iconset")
            guard export.pathExtension == "iconset",
                  try FileManager.default.contentsOfDirectory(atPath: export.path).isEmpty else {
                return XCTFail("Use a new empty iconset directory")
            }
        }
        for points in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let side = points * scale
                let image = try XCTUnwrap(DockIconStyle.standard.raster(pixels: side))
                XCTAssertEqual(image.width, side)
                XCTAssertEqual(image.height, side)
                let bitmap = NSBitmapImageRep(cgImage: image)
                // The inside edge of the Ember stem must retain its warm tint.
                let center = try XCTUnwrap(bitmap.colorAt(x: side / 2, y: side * 27 / 64)?.usingColorSpace(.sRGB))
                XCTAssertGreaterThan(center.alphaComponent, 0.99)
                XCTAssertGreaterThan(center.redComponent, center.greenComponent + 0.14)
                let corner = try XCTUnwrap(bitmap.colorAt(x: 0, y: 0))
                XCTAssertLessThan(corner.alphaComponent, 0.1)
                if let export {
                    let file = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
                    let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    try data.write(to: export.appendingPathComponent(file), options: .withoutOverwriting)
                }
            }
        }
    }

    func testEveryAppearanceHasAnImageAndInvalidSizesAreRefused() async {
        for style in DockIconStyle.allCases {
            XCTAssertEqual(style.raster(pixels: 64)?.width, 64)
        }
        XCTAssertNil(DockIconStyle.standard.raster(pixels: 0))
        XCTAssertNil(DockIconStyle.standard.raster(pixels: 1025))
    }
}
