import Darwin
import OpenGL
import OpenGL.GL3
import XCTest
@testable import Fastio

/// Overhead measurements for system PiP. Opt-in (FASTIO_PIP_BENCH=1): they
/// need a real GPU context and are timing-sensitive, so CI skips them.
/// Results print as `PIPBENCH key=value` lines for the report.
final class PictureInPictureOverheadTests: XCTestCase {
    private var enabled: Bool { ProcessInfo.processInfo.environment["FASTIO_PIP_BENCH"] == "1" }

    private static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return s(usage.ru_utime) + s(usage.ru_stime)
    }

    /// PiP off: the only new per-frame work is this locked nil check.
    func testOffPathCheckCost() throws {
        try XCTSkipUnless(enabled, "set FASTIO_PIP_BENCH=1")
        let mpv = EmbeddedMPV()
        let iterations = 2_000_000
        var hits = 0
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<iterations where mpv.needsPictureInPictureDraw { hits += 1 }
        let ns = Double(DispatchTime.now().uptimeNanoseconds - start) / Double(iterations)
        XCTAssertEqual(hits, 0)
        print(String(format: "PIPBENCH off_check_ns=%.1f off_cpu_pct_at_60fps=%.5f", ns, ns * 60 / 1e9 * 100))
        XCTAssertLessThan(ns, 1_000, "the off path must stay well under a microsecond per frame")
    }

    /// PiP on: the sink's own per-frame cost on a real offscreen GL context.
    func testOnPathSinkCost() throws {
        try XCTSkipUnless(enabled, "set FASTIO_PIP_BENCH=1")
        let core = CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue)
        let attributes: [CGLPixelFormatAttribute] = [kCGLPFAOpenGLProfile, core, kCGLPFAAccelerated,
                                                     kCGLPFAAllowOfflineRenderers, CGLPixelFormatAttribute(rawValue: 0)]
        var pf: CGLPixelFormatObj?
        var count: GLint = 0
        guard CGLChoosePixelFormat(attributes, &pf, &count) == kCGLNoError, let pf else { throw XCTSkip("no GL") }
        defer { CGLReleasePixelFormat(pf) }
        var cgl: CGLContextObj?
        guard CGLCreateContext(pf, nil, &cgl) == kCGLNoError, let cgl else { throw XCTSkip("no GL context") }
        defer { CGLReleaseContext(cgl) }
        CGLSetCurrentContext(cgl)
        defer { CGLSetCurrentContext(nil) }

        for (width, height) in [(1280, 720), (1920, 1080)] {
            let sink = PiPFrameSink(width: width, height: height)
            let frames = 600
            var enqueued = 0
            var drawSize = (0, 0)
            // Warm the pool and texture cache.
            for _ in 0..<10 { _ = sink.render(cgl: cgl) { _, _, _ in glClear(GLbitfield(GL_COLOR_BUFFER_BIT)) } }
            let cpu0 = Self.cpuSeconds()
            let wall0 = DispatchTime.now().uptimeNanoseconds
            for frame in 0..<frames {
                let ok = sink.render(cgl: cgl) { _, w, h in
                    drawSize = (w, h)
                    glClearColor(GLfloat(frame % 255) / 255, 0.2, 0.3, 1)
                    glClear(GLbitfield(GL_COLOR_BUFFER_BIT))
                }
                if ok { enqueued += 1 }
                // Pace like 60 fps playback so the renderer can drain.
                usleep(16_000)
            }
            let cpu = Self.cpuSeconds() - cpu0
            let wall = Double(DispatchTime.now().uptimeNanoseconds - wall0) / 1e9
            sink.teardown(cgl: cgl)
            let stats = sink.stats
            print(String(format: "PIPBENCH on_%dx%d cpu_ms_per_frame=%.3f cpu_pct=%.2f enqueued=%d skipped=%d wall_s=%.2f",
                         width, height, cpu / Double(frames) * 1000, cpu / wall * 100, enqueued, stats.skipped, wall))
            XCTAssertEqual(drawSize.0, width)
            XCTAssertEqual(drawSize.1, height)
            XCTAssertGreaterThan(enqueued, frames / 2, "the sink must actually deliver frames")
            XCTAssertFalse(sink.render(cgl: cgl) { _, _, _ in XCTFail("render after teardown") })
        }
    }
}
