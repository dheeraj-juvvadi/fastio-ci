import XCTest
import CoreVideo
import CMPV
@testable import Fastio

final class WindowVideoSurfaceTests: XCTestCase {
    private let size = SampleBufferFrameSink.Size(width: 8, height: 6)!

    func testFrameLeadLeavesFilmAndUnknownRatesAlone() {
        for fps: Double? in [nil, .nan, .infinity, 0, 23.976, 24, 30, 120] {
            XCTAssertEqual(WindowVideoSurface.lead(for: fps), "0.006")
        }
        for fps in [47.952, 48, 50, 59.94, 60, 60.000004] {
            XCTAssertEqual(WindowVideoSurface.lead(for: fps), "0.012")
        }
    }

    func testCopiesOnlyActiveRowsWithPaddedSourceAndFlipsOrigin() throws {
        var data = (0..<240).map { UInt8($0) }
        var surface = FastioSurface()
        surface.stride = 40
        surface.count = 1
        surface.overlay = 72
        surface.rects.0 = FastioOverlayRect(x: 1, y: 1, width: 2, height: 2)
        let update = try data.withUnsafeBufferPointer { pixels in
            surface.pixels = pixels.baseAddress
            return try XCTUnwrap(WindowVideoSurface.copyOverlay(&surface, size: size))
        }
        // The player can reuse the scratch image immediately after rendering.
        data = Array(repeating: 0, count: data.count)
        XCTAssertEqual(update.generation, 72)
        XCTAssertEqual(update.tiles.count, 1)
        let tile = try XCTUnwrap(update.tiles.first)
        XCTAssertEqual(tile.frame, CGRect(x: 1, y: 3, width: 2, height: 2))
        XCTAssertEqual(tile.image.bytesPerRow, 8)
        let copy = try XCTUnwrap(tile.image.dataProvider?.data)
        XCTAssertEqual(copy as Data, Data((Array(44..<52) + Array(84..<92)).map(UInt8.init)))
    }

    func testInvalidRectanglesAndShortRowsFallBackBeforeAccessingPixels() {
        var surface = FastioSurface()
        let bytes = [UInt8](repeating: 0, count: 192)
        bytes.withUnsafeBufferPointer { ptr in
            surface.pixels = ptr.baseAddress
            surface.count = 1
            surface.stride = 32
            for r in [FastioOverlayRect(x: -1, y: 1, width: 2, height: 3),
                      FastioOverlayRect(x: 6, y: 3, width: 3, height: 2),
                      FastioOverlayRect(x: 6, y: 3, width: 2, height: 4),
                      FastioOverlayRect(x: 0, y: 0, width: 0, height: 2)] {
                surface.rects.0 = r
                XCTAssertNil(WindowVideoSurface.copyOverlay(&surface, size: size))
            }
            surface.rects.0 = FastioOverlayRect(x: 1, y: 0, width: 2, height: 2)
            surface.stride = 31
            XCTAssertNil(WindowVideoSurface.copyOverlay(&surface, size: size))
        }
    }

    func testMissingDataAndOverfullOverlayAreRejectedAndEmptyMeansClear() {
        var surface = FastioSurface()
        surface.stride = 32
        surface.count = 1
        surface.rects.0 = FastioOverlayRect(x: 1, y: 1, width: 2, height: 2)
        XCTAssertNil(WindowVideoSurface.copyOverlay(&surface, size: size))
        surface.count = Int32(FASTIO_SURFACE_RECTS) + 1
        XCTAssertNil(WindowVideoSurface.copyOverlay(&surface, size: size))
        surface.count = 0
        XCTAssertEqual(WindowVideoSurface.copyOverlay(&surface, size: size)?.tiles.count, 0)
    }

    @MainActor func testSubtitleClearWinsWhileMainQueueIsBusy() async throws {
        let target = WindowVideoSurface()
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 8, 6, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
        let pb = try XCTUnwrap(buffer)
        var surface = FastioSurface()
        surface.stride = 32
        surface.count = 1
        surface.overlay = 42
        surface.rects.0 = FastioOverlayRect(x: 1, y: 1, width: 2, height: 2)
        let update = try [UInt8](repeating: 255, count: 192).withUnsafeBufferPointer { ptr in
            surface.pixels = ptr.baseAddress
            return try XCTUnwrap(WindowVideoSurface.copyOverlay(&surface, size: size))
        }
        target.overlay.frame = CGRect(x: 0, y: 0, width: 4, height: 3)
        target.presented(.init(pixelBuffer: pb, update: update))
        target.clear()
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        XCTAssertEqual(target.overlay.sublayers?.count ?? 0, 0)
        XCTAssertFalse(target.isPresenting)
        target.presented(.init(pixelBuffer: pb, update: update))
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        XCTAssertEqual(target.overlay.sublayers?.first?.frame, CGRect(x: 0.5, y: 1.5, width: 1, height: 1))
        target.presented(.init(pixelBuffer: pb, update: nil))
        XCTAssertEqual(target.overlay.sublayers?.count, 1)
        target.clear()
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        XCTAssertEqual(target.overlay.sublayers?.count ?? 0, 0)
    }
}
