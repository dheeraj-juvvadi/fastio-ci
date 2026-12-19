import CoreGraphics
import XCTest
@testable import Fastio

final class WindowVideoRasterTests: XCTestCase {
    private typealias Sink = SampleBufferFrameSink

    private func raster(_ w: Int64 = 1920, _ h: Int64 = 1080, dw: Int64 = 1920, dh: Int64 = 1080,
                        rotation: Int64 = 0, gamma: String = "bt.1886") -> WindowVideoRaster? {
        WindowVideoRaster(width: w, height: h, displayWidth: dw, displayHeight: dh,
                          rotation: rotation, transfer: gamma)
    }

    func testResizeKeepsBothSourceAxesAndEveryPixelInSmallerWindows() throws {
        let source = try XCTUnwrap(raster())
        let standard = try XCTUnwrap(Sink.Size(width: 2880, height: 1800))
        XCTAssertEqual(source.fit(standard), Sink.Size(width: 1920, height: 1200))
        let wide = try XCTUnwrap(Sink.Size(width: 3840, height: 1600))
        XCTAssertEqual(source.fit(wide), Sink.Size(width: 2592, height: 1080))
        let desktop = try XCTUnwrap(Sink.Size(width: 5120, height: 2880))
        XCTAssertEqual(source.fit(desktop), Sink.Size(width: 2560, height: 1440))
        for (w, h) in [(1440, 900), (1920, 1080), (2160, 900), (1080, 1920)] {
            let size = try XCTUnwrap(Sink.Size(width: w, height: h))
            XCTAssertEqual(source.fit(size), size)
        }
    }

    func testUnknownHDRRotatedAndLargeInputsUseFullBacking() {
        XCTAssertNil(raster(3840, 2160))
        XCTAssertNil(raster(0, 0))
        XCTAssertNil(raster(1920, 1081))
        XCTAssertNil(raster(dw: 2560))
        XCTAssertNil(raster(dh: 0))
        XCTAssertNil(raster(rotation: 90))
        for gamma in ["pq", "hlg", "unknown", ""] { XCTAssertNil(raster(gamma: gamma)) }
    }

    func testEarlyTrackHintRequiresUnambiguousStandardAVC() {
        func hint(width: Int64 = 1920, height: Int64 = 1080, par: Double = 1, rotation: Int64 = 0,
                  profile: String = "Constrained Baseline") -> WindowVideoRaster? {
            WindowVideoRaster(avcWidth: width, height: height, pixelAspect: par, rotation: rotation, profile: profile)
        }
        XCTAssertNotNil(hint())
        XCTAssertNotNil(hint(width: 1280, height: 720, profile: "Main"))
        XCTAssertNil(hint(width: 3840))
        XCTAssertNil(hint(height: 1200))
        XCTAssertNil(hint(width: 0))
        XCTAssertNil(hint(par: 1.33))
        XCTAssertNil(hint(rotation: 90))
        XCTAssertNil(hint(profile: "High 10"))
    }

    func testRenditionChangesAndRetirementCannotLeaveAStalePresentationSize() {
        var state = Sink.State(width: 2880, height: 1800)
        state.setWindowSource(raster())
        XCTAssertEqual(state.size, Sink.Size(width: 1920, height: 1200))
        state.resize(width: 3840, height: 2160)
        XCTAssertEqual(state.size, Sink.Size(width: 1920, height: 1080))
        state.setWindowSource(nil)
        XCTAssertEqual(state.size, Sink.Size(width: 3840, height: 2160))
        XCTAssertTrue(state.retire())
        state.setWindowSource(raster())
        XCTAssertNil(state.size)
    }

    func testPointerHitsTheSameTimelinePixelInBothPresentations() throws {
        let frame = CGSize(width: 2880, height: 1800)
        let drawable = try XCTUnwrap(Sink.Size(width: 2880, height: 1800))
        let size = try XCTUnwrap(raster()?.fit(drawable))
        let point = CGPoint(x: 2160, y: 180)
        let native = try XCTUnwrap(WindowVideoRaster.pointer(point, backing: frame, raster: nil))
        let scaled = try XCTUnwrap(WindowVideoRaster.pointer(point, backing: frame, raster: size))
        XCTAssertEqual(native.x, 2160)
        XCTAssertEqual(native.y, 1620)
        XCTAssertEqual(scaled.x, 1440)
        XCTAssertEqual(scaled.y, 1080)
        let last = try XCTUnwrap(WindowVideoRaster.pointer(CGPoint(x: 3000, y: -1), backing: frame, raster: size))
        XCTAssertEqual(last.x, 1919)
        XCTAssertEqual(last.y, 1199)
        XCTAssertNil(WindowVideoRaster.pointer(point, backing: .zero, raster: size))
    }

    func testPressureRecoveryHappensOnceBeforeRealFallbackAndRearmsOnSuccess() {
        var delivery = WindowFrameDelivery()
        for _ in 0..<2 {
            for i in 1...3 {
                XCTAssertEqual(delivery.accept(.busy, afterRetry: false), .retry)
                XCTAssertEqual(delivery.accept(.busy, afterRetry: true), .drop)
                XCTAssertEqual(delivery.shouldRecoverPressure, i == 2)
            }
            XCTAssertEqual(delivery.accept(.enqueued, afterRetry: false), .displayed)
            XCTAssertFalse(delivery.shouldRecoverPressure)
        }
    }
}
