import CoreVideo
import XCTest
@testable import Fastio

/// Synthetic dimensions and small CoreVideo buffers. No GL context,
/// playback, window, account or network is involved.
final class SampleBufferFrameSinkTests: XCTestCase {
    private typealias Sink = SampleBufferFrameSink

    func testBusyOnlyMeansRendererBackpressureOrThePoolLimit() {
        XCTAssertNil(Sink.refusal(failed: false, ready: true))
        XCTAssertEqual(Sink.refusal(failed: false, ready: false), .busy)
        XCTAssertEqual(Sink.refusal(failed: true, ready: false), .unavailable)
        XCTAssertEqual(Sink.refusal(failed: true, ready: true), .unavailable)
        XCTAssertEqual(Sink.Pool.failure(kCVReturnWouldExceedAllocationThreshold), .busy)
        XCTAssertEqual(Sink.Pool.failure(kCVReturnInvalidPixelBufferAttributes), .unavailable)
        XCTAssertEqual(Sink.Pool.failure(kCVReturnAllocationFailed), .unavailable)
    }

    func testWindowSizesStayExactWhilePiPChoosesItsOwnBound() throws {
        let main = try XCTUnwrap(Sink.Size(width: 2880, height: 1800))
        XCTAssertEqual(main.width, 2880)
        XCTAssertEqual(main.height, 1800)
        let pip = PiPFrameSizing.pixelSize(window: CGSize(width: 1440, height: 900), scale: 2, aspect: 16.0 / 9)
        XCTAssertEqual(pip.width, 1920)
        var state = PiPFrameSink.State(width: pip.width, height: pip.height)
        state.resize(width: 3840, height: 2160)
        XCTAssertEqual(state.size?.width, 3840)
        XCTAssertEqual(state.size?.height, 2160)
        state.resize(width: 2153, height: 1199)
        XCTAssertEqual(state.size?.width, 2153)
        XCTAssertEqual(state.size?.height, 1199)
        state.resize(width: main.width, height: main.height)
        XCTAssertEqual(state.size, main)
    }

    func testInvalidSizeNeverReusesAStaleFrameAndRetirementIsFinal() {
        var state = Sink.State(width: 640, height: 360)
        for (width, height) in [(0, 1), (-1, 100), (10, 0), (Int.max, 2), (2, Int.max),
                                (Int(Int32.max), Int(Int32.max))] {
            state.resize(width: width, height: height)
            XCTAssertNil(state.size)
        }
        state.resize(width: 720, height: 480)
        XCTAssertEqual(state.size, Sink.Size(width: 720, height: 480))
        state.record(.busy)
        state.record(.unavailable)
        state.record(.enqueued)
        XCTAssertEqual(state.pressure.skipped, 2)
        XCTAssertEqual(state.pressure.enqueued, 1)
        XCTAssertTrue(state.retire())
        state.resize(width: 320, height: 240)
        state.record(.enqueued)
        XCTAssertNil(state.size)
        XCTAssertEqual(state.pressure.enqueued, 1)
        XCTAssertFalse(state.retire())
    }

    func testThreeHeldIOSurfacesRejectAFourthAndRecycleOnRelease() throws {
        let size = try XCTUnwrap(Sink.Size(width: 64, height: 32))
        let pool = try XCTUnwrap(Sink.Pool(size: size))
        XCTAssertEqual(Sink.Pool.limit, 3)
        var held = [CVPixelBuffer]()
        for _ in 0..<3 {
            let result = pool.withBuffer { buffer in
                XCTAssertEqual(CVPixelBufferGetPixelFormatType(buffer), kCVPixelFormatType_32BGRA)
                XCTAssertNotNil(CVPixelBufferGetIOSurface(buffer))
                XCTAssertEqual(CVPixelBufferGetWidth(buffer), size.width)
                XCTAssertEqual(CVPixelBufferGetHeight(buffer), size.height)
                held.append(buffer)
                return .enqueued
            }
            XCTAssertEqual(result, .enqueued)
        }
        XCTAssertEqual(held.count, 3)
        let refusal = pool.withBuffer { _ in
            XCTFail("A fourth retained surface must never enter the draw closure.")
            return .unavailable
        }
        XCTAssertEqual(refusal, .busy)
        held.removeLast()
        XCTAssertEqual(pool.withBuffer { _ in .enqueued }, .enqueued)
        withExtendedLifetime(held) {}
        held.removeAll()
        pool.releaseUnused()
        XCTAssertEqual(pool.withBuffer { _ in .enqueued }, .enqueued)
    }
}
