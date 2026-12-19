import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import OpenGL
import OpenGL.GL3
import XCTest
@testable import Fastio

/// Opt-in hardware check. Read back what AVFoundation is displaying, never
/// the drawing framebuffer or a separate buffer allocated for the test.
final class WindowSurfacePresentationTests: XCTestCase {
    private final class OffscreenWindow: NSWindow {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        override func constrainFrameRect(_ rect: NSRect, to screen: NSScreen?) -> NSRect { rect }
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    @MainActor
    func testDisplayedPixelsAcrossReplacementAndOddResize() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FASTIO_WINDOW_SURFACE_TEST"] == "1",
                          "Set FASTIO_WINDOW_SURFACE_TEST=1 on a Mac with hardware OpenGL.")
        _ = NSApplication.shared
        let window = OffscreenWindow(contentRect: NSRect(x: -30_000, y: -30_000, width: 640, height: 360),
                                     styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.orderOut(nil); window.close() }
        guard !NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) else {
            throw Failure("No safe offscreen position for the test layer.")
        }
        let host = try XCTUnwrap(window.contentView)
        host.wantsLayer = true
        let root = try XCTUnwrap(host.layer)
        let sink = SampleBufferFrameSink(width: 640, height: 360)

        // copyDisplayedPixelBuffer() requires a paused renderer. The sink's
        // DisplayImmediately samples replace each other even at zero rate.
        let clock = CMClockGetHostTimeClock()
        var created: CMTimebase?
        guard CMTimebaseCreateWithSourceClock(allocator: nil, sourceClock: clock, timebaseOut: &created) == noErr,
              let paused = created, CMTimebaseSetTime(paused, time: CMClockGetTime(clock)) == noErr,
              CMTimebaseSetRate(paused, rate: 0) == noErr else { throw Failure("Cannot pause the display clock.") }
        sink.displayLayer.controlTimebase = paused
        sink.displayLayer.frame = host.bounds
        root.addSublayer(sink.displayLayer)
        defer { sink.displayLayer.removeFromSuperlayer() }
        window.orderBack(nil)
        guard !NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) else {
            throw Failure("The test window was moved onscreen.")
        }

        // Keep the GL context current on one thread, without blocking AppKit
        // while it commits the layer and AVFoundation presents the samples.
        try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
            DispatchQueue(label: "FastioTests.WindowSurface").async {
                do {
                    try Self.exercise(sink)
                    completion.resume()
                } catch {
                    completion.resume(throwing: error)
                }
            }
        }
    }

    private static func exercise(_ sink: SampleBufferFrameSink) throws {
        let core = CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue)
        let attributes: [CGLPixelFormatAttribute] = [kCGLPFAOpenGLProfile, core, kCGLPFAAccelerated,
                                                     kCGLPFAAllowOfflineRenderers, CGLPixelFormatAttribute(rawValue: 0)]
        var pf: CGLPixelFormatObj?
        var count: GLint = 0
        guard CGLChoosePixelFormat(attributes, &pf, &count) == kCGLNoError, let pf else {
            throw Failure("No accelerated OpenGL pixel format.")
        }
        defer { CGLReleasePixelFormat(pf) }
        var cgl: CGLContextObj?
        guard CGLCreateContext(pf, nil, &cgl) == kCGLNoError, let cgl else {
            throw Failure("Cannot create an OpenGL context.")
        }
        defer { CGLReleaseContext(cgl) }
        let previous = CGLGetCurrentContext()
        guard CGLSetCurrentContext(cgl) == kCGLNoError else { throw Failure("Cannot bind the GL context.") }
        defer { CGLSetCurrentContext(previous) }
        defer { sink.teardown(cgl: cgl) }

        // A new pattern at unchanged dimensions catches stuck frames. Return
        // to the initial size after replacing the pool to catch stale reuse.
        let sizes = [(640, 360), (640, 360), (2153, 1199), (640, 360)]
        for (phase, (width, height)) in sizes.enumerated() {
            if phase > 0 { sink.resize(width: width, height: height) }
            try present(sink, cgl: cgl, width: width, height: height, phase: phase)
        }
    }

    private static func present(_ sink: SampleBufferFrameSink, cgl: CGLContextObj,
                                width: Int, height: Int, phase: Int) throws {
        let renderer = sink.displayLayer.sampleBufferRenderer
        let label = "Frame \(phase + 1) at \(width)x\(height)"
        let deadline = ContinuousClock.now + .seconds(2)
        var submitted = false
        var last = "renderer remained busy"
        repeat {
            if !submitted {
                var drew = false
                let result = sink.renderStatus(cgl: cgl) { fbo, w, h in
                    guard fbo != 0, w == width, h == height else { return }
                    paint(width: w, height: h, phase: phase)
                    drew = true
                }
                switch result {
                case .unavailable: throw Failure("\(label) could not be submitted.")
                case .busy: break
                case .enqueued:
                    guard drew, glGetError() == GLenum(GL_NO_ERROR) else { throw Failure("\(label) failed to draw.") }
                    submitted = true
                }
            }
            if renderer.status == .failed { throw Failure("\(label) failed in AVFoundation.") }
            if submitted {
                let mismatch: String? = autoreleasepool {
                    guard let pixel = renderer.copyDisplayedPixelBuffer() else { return "no displayed image" }
                    return difference(pixel, width: width, height: height, phase: phase)
                }
                guard let mismatch else { return }
                last = mismatch
            }
            Thread.sleep(forTimeInterval: 0.01)
        } while ContinuousClock.now < deadline
        throw Failure("\(label) timed out waiting for displayed pixels (\(last)).")
    }

    private static func paint(width: Int, height: Int, phase: Int) {
        let rgb: [(GLfloat, GLfloat, GLfloat)] = [(1, 0, 0), (0, 1, 0), (0, 0, 1), (1, 1, 0)]
        glEnable(GLenum(GL_SCISSOR_TEST))
        defer { glDisable(GLenum(GL_SCISSOR_TEST)) }
        for corner in 0..<4 {
            let x = corner % 2 * (width / 2)
            let y = corner / 2 * (height / 2)
            glScissor(GLint(x), GLint(y), GLsizei(x == 0 ? width / 2 : width - x),
                      GLsizei(y == 0 ? height / 2 : height - y))
            let (r, g, b) = rgb[(corner + phase) % 4]
            glClearColor(r, g, b, 1)
            glClear(GLbitfield(GL_COLOR_BUFFER_BIT))
        }
    }

    private static func difference(_ pixel: CVPixelBuffer, width: Int, height: Int, phase: Int) -> String? {
        let w = CVPixelBufferGetWidth(pixel), h = CVPixelBufferGetHeight(pixel)
        guard w == width, h == height else { return "displayed \(w)x\(h)" }
        guard CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_32BGRA else { return "expected BGRA" }
        guard CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else { return "lock failed" }
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
        let stride = CVPixelBufferGetBytesPerRow(pixel)
        guard stride >= 4 * w, let bytes = CVPixelBufferGetBaseAddress(pixel)?.assumingMemoryBound(to: UInt8.self)
        else { return "invalid pixel storage" }

        // GL's bottom row (y = 0) must be the top BGRA row. Check the very
        // last row and column as well, including the odd-size padded stride.
        let bgra: [[UInt8]] = [[0, 0, 255, 255], [0, 255, 0, 255], [255, 0, 0, 255], [0, 255, 255, 255]]
        let corners = [(0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1)]
        for (index, (x, y)) in corners.enumerated() {
            let start = bytes.advanced(by: y * stride + 4 * x)
            let actual = Array(UnsafeBufferPointer(start: start, count: 4))
            let expected = bgra[(index + phase) % 4]
            if actual != expected { return "(\(x),\(y)) BGRA \(actual), expected \(expected)" }
        }
        return nil
    }
}
