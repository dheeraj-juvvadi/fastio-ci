import AVFoundation
import CMPV
import CoreMedia
import CoreVideo
import OpenGL
import OpenGL.GL3

/// Pixel size of the frames handed to system Picture in Picture: the PiP
/// window's pixel size, kept to the video aspect, capped so a large PiP never
/// costs more than a 1080p render. Even dimensions keep CoreVideo happy.
enum PiPFrameSizing {
    static let maxWidth = 1920
    static let fallback = (width: 1280, height: 720)

    static func pixelSize(window: CGSize, scale: CGFloat, aspect: Double) -> (width: Int, height: Int) {
        let ratio = aspect.isFinite && aspect > 0 ? aspect : 16.0 / 9
        let requested = Double(window.width * max(scale, 1))
        guard requested.isFinite, requested >= 2 else {
            return even(width: Double(fallback.width), ratio: ratio)
        }
        return even(width: min(requested, Double(maxWidth)), ratio: ratio)
    }

    private static func even(width: Double, ratio: Double) -> (width: Int, height: Int) {
        var w = max(2, Int(width.rounded()))
        var h = max(2, Int((width / ratio).rounded()))
        w -= w % 2
        h -= h % 2
        return (w, h)
    }
}

/// Whether a frame may be enqueued. A renderer that is not ready drops the
/// frame instead of queueing it: PiP must never build latency or memory.
struct PiPBackPressure {
    private(set) var enqueued = 0
    private(set) var skipped = 0
    mutating func admit(ready: Bool) -> Bool {
        if ready { enqueued += 1 } else { skipped += 1 }
        return ready
    }
}

/// Only window presentation supplies a source raster. The PiP controller
/// selects its own constrained size independently.
typealias PiPFrameSink = SampleBufferFrameSink

/// Draw straight into a BGRA IOSurface and submit the corresponding sample
/// without a CPU copy. The display queue owns every GL and CoreVideo object.
/// Resizing only publishes dimensions for the next draw.
final class SampleBufferFrameSink: @unchecked Sendable {
    enum Result: Equatable, Sendable { case enqueued, busy, unavailable }

    struct Size: Equatable, Sendable {
        let width: Int
        let height: Int

        init?(width: Int, height: Int) {
            guard width > 0, height > 0, width <= Int32.max, height <= Int32.max,
                  width <= Int.max / 4 / height else { return nil }
            self.width = width
            self.height = height
        }
    }

    /// Keep dimensions and retirement under a short lock. Do not hold it
    /// while allocating, rendering or asking AVFoundation to accept a frame.
    struct State {
        private var drawable: Size?
        private var source: WindowVideoRaster?
        var size: Size? {
            guard let drawable else { return nil }
            return source?.fit(drawable) ?? drawable
        }
        private(set) var torn = false
        private(set) var pressure = PiPBackPressure()

        init(width: Int, height: Int) {
            drawable = Size(width: width, height: height)
        }

        mutating func resize(width: Int, height: Int) {
            guard !torn else { return }
            drawable = Size(width: width, height: height)
        }

        mutating func setWindowSource(_ value: WindowVideoRaster?) {
            guard !torn else { return }
            source = value
        }

        mutating func record(_ result: Result) {
            guard !torn else { return }
            _ = pressure.admit(ready: result == .enqueued)
        }

        mutating func retire() -> Bool {
            guard !torn else { return false }
            torn = true
            drawable = nil
            source = nil
            return true
        }
    }

    struct Pool {
        static let limit = 3
        let size: Size
        private let pool: CVPixelBufferPool
        private let allocationAttributes = [kCVPixelBufferPoolAllocationThresholdKey: Pool.limit] as CFDictionary

        init?(size: Size) {
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: size.width,
                kCVPixelBufferHeightKey: size.height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                kCVPixelBufferOpenGLCompatibilityKey: true
            ]
            var created: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &created) == kCVReturnSuccess,
                  let created else { return nil }
            pool = created
            self.size = size
        }

        func releaseUnused() {
            CVPixelBufferPoolFlush(pool, .excessBuffers)
        }

        static func failure(_ status: CVReturn) -> Result {
            status == kCVReturnWouldExceedAllocationThreshold ? .busy : .unavailable
        }

        func withBuffer(_ body: (CVPixelBuffer) -> Result) -> Result {
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, allocationAttributes, &buffer)
            guard status == kCVReturnSuccess else { return Self.failure(status) }
            guard let buffer, CVPixelBufferGetWidth(buffer) == size.width,
                  CVPixelBufferGetHeight(buffer) == size.height,
                  CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return .unavailable }
            return body(buffer)
        }
    }

    let displayLayer = AVSampleBufferDisplayLayer()
    // Set by the host before attaching the render context. PiP has no
    // separate layer for subtitles and continues to use the GL compositor.
    private(set) var windowSurface: WindowVideoSurface?

    @MainActor func installWindowOverlay(in parent: CALayer) {
        let surface = WindowVideoSurface()
        surface.overlay.frame = parent.bounds
        parent.addSublayer(surface.overlay)
        windowSurface = surface
    }

    private let lock = NSLock()
    private var state: State
    private var pool: Pool?
    private var cache: CVOpenGLTextureCache?
    private var cacheContext: CGLContextObj?
    private var fbo: GLuint = 0
    private var format: CMVideoFormatDescription?

    init(width: Int, height: Int) {
        state = State(width: width, height: height)
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = CGColor(gray: 0, alpha: 1)
    }

    func resize(width: Int, height: Int) {
        lock.withLock { state.resize(width: width, height: height) }
    }

    func setWindowSource(_ value: WindowVideoRaster?) {
        lock.withLock { state.setWindowSource(value) }
    }

    var presentationSize: Size? { lock.withLock { state.size } }

    /// A compositor can temporarily keep all allocated surfaces, especially
    /// during resize or a display switch. Clear queued frames once before
    /// falling back, without blanking the last picture or replacing the pool.
    func recoverPressure() {
        displayLayer.sampleBufferRenderer.flush()
        pool?.releaseUnused()
    }

    var stats: PiPBackPressure { lock.withLock { state.pressure } }

    @discardableResult
    func render(cgl: CGLContextObj, draw: (_ fbo: GLuint, _ width: Int, _ height: Int) -> Void) -> Bool {
        renderStatus(cgl: cgl, draw: draw) == .enqueued
    }

    /// Busy is transient and always precedes drawing. A late failure can
    /// still follow a successful GL pass, so callers track whether draw ran.
    func renderStatus(cgl: CGLContextObj, windowContext: OpaquePointer? = nil,
                      draw: (_ fbo: GLuint, _ width: Int, _ height: Int) -> Void) -> Result {
        guard let size = lock.withLock({ state.size }) else { return .unavailable }
        let result = submit(cgl: cgl, size: size, windowContext: windowContext, draw: draw)
        lock.withLock { state.record(result) }
        return result
    }

    static func refusal(failed: Bool, ready: Bool) -> Result? {
        if failed { return .unavailable }
        return ready ? nil : .busy
    }

    private func submit(cgl: CGLContextObj, size: Size, windowContext: OpaquePointer?,
                        draw: (GLuint, Int, Int) -> Void) -> Result {
        guard CGLGetCurrentContext() == cgl, cacheContext == nil || cacheContext == cgl else { return .unavailable }
        let renderer = displayLayer.sampleBufferRenderer
        // A native read waits on mpv's presentation clock without allocating
        // a new surface. A frame notification can arrive before the previous
        // frame leaves the display queue, especially at 60 fps. Check actual
        // capacity at its deadline, not at the early notification.
        let native = windowContext != nil && windowSurface?.isPresenting == true
        if let reason = Self.refusal(failed: renderer.status == .failed, ready: native || renderer.isReadyForMoreMediaData) {
            if reason == .unavailable { renderer.flush() }
            return reason
        }
        if let windowContext, let windowSurface,
           let frame = windowSurface.read(windowContext, size: size),
           let sample = makeSample(frame.pixelBuffer) {
            defer { mpv_render_context_report_swap(windowContext) }
            guard renderer.isReadyForMoreMediaData else { return .busy }
            renderer.enqueue(sample)
            guard renderer.status != .failed else { return .unavailable }
            windowSurface.presented(frame)
            if pool != nil { releasePool() }
            return .enqueued
        }
        if native && !renderer.isReadyForMoreMediaData { return .busy }
        guard prepare(cgl: cgl, size: size), let pool, let cache else { return .unavailable }
        return pool.withBuffer { buffer in
            let rendered = renderBuffer(buffer, size: size, cache: cache, draw: draw)
            CVOpenGLTextureCacheFlush(cache, 0)
            guard rendered, let sample = makeSample(buffer) else { return .unavailable }
            renderer.enqueue(sample)
            windowSurface?.clear()
            return renderer.status == .failed ? .unavailable : .enqueued
        }
    }

    private func renderBuffer(_ buffer: CVPixelBuffer, size: Size, cache: CVOpenGLTextureCache,
                              draw: (GLuint, Int, Int) -> Void) -> Bool {
        var texture: CVOpenGLTexture?
        guard CVOpenGLTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, &texture) == kCVReturnSuccess,
              let texture else { return false }
        let target = CVOpenGLTextureGetTarget(texture)
        let name = CVOpenGLTextureGetName(texture)
        guard target != 0, name != 0 else { return false }

        var previousDraw = GLint(0), previousRead = GLint(0)
        var viewport = [GLint](repeating: 0, count: 4)
        glGetIntegerv(GLenum(GL_DRAW_FRAMEBUFFER_BINDING), &previousDraw)
        glGetIntegerv(GLenum(GL_READ_FRAMEBUFFER_BINDING), &previousRead)
        glGetIntegerv(GLenum(GL_VIEWPORT), &viewport)
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), fbo)
        glFramebufferTexture2D(GLenum(GL_FRAMEBUFFER), GLenum(GL_COLOR_ATTACHMENT0), target, name, 0)
        defer {
            // The video renderer may have rebound an intermediate FBO.
            glBindFramebuffer(GLenum(GL_FRAMEBUFFER), fbo)
            glFramebufferTexture2D(GLenum(GL_FRAMEBUFFER), GLenum(GL_COLOR_ATTACHMENT0), target, 0, 0)
            glBindFramebuffer(GLenum(GL_DRAW_FRAMEBUFFER), GLuint(bitPattern: previousDraw))
            glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), GLuint(bitPattern: previousRead))
            glViewport(viewport[0], viewport[1], viewport[2], viewport[3])
            glFlush()
            withExtendedLifetime(texture) {}
        }
        guard glCheckFramebufferStatus(GLenum(GL_FRAMEBUFFER)) == GLenum(GL_FRAMEBUFFER_COMPLETE) else { return false }
        glViewport(0, 0, GLsizei(size.width), GLsizei(size.height))
        draw(fbo, size.width, size.height)
        return true
    }

    /// Called by the serial draw/retirement path. Never delete a framebuffer
    /// name in another context, even if a later renderer uses the same name.
    func teardown(cgl: CGLContextObj?) {
        guard lock.withLock({ state.retire() }) else { return }
        windowSurface?.clear()
        if let cgl, cacheContext == cgl, CGLGetCurrentContext() == cgl {
            if fbo != 0 { glDeleteFramebuffers(1, &fbo) }
            if let cache { CVOpenGLTextureCacheFlush(cache, 0) }
        }
        fbo = 0
        cache = nil
        cacheContext = nil
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        releasePool()
    }

    private func releasePool() {
        format = nil
        pool?.releaseUnused()
        pool = nil
    }

    private func prepare(cgl: CGLContextObj, size: Size) -> Bool {
        if cache == nil {
            var created: CVOpenGLTextureCache?
            guard let pf = CGLGetPixelFormat(cgl),
                  CVOpenGLTextureCacheCreate(nil, nil, cgl, pf, nil, &created) == kCVReturnSuccess,
                  let created else { return false }
            cache = created
            cacheContext = cgl
        }
        if fbo == 0 {
            glGenFramebuffers(1, &fbo)
            guard fbo != 0 else { return false }
        }
        if pool?.size != size {
            if pool != nil {
                // Discard queued old-size frames and recycle idle surfaces
                // before allocating the new pool. Keep the displayed image.
                displayLayer.sampleBufferRenderer.flush()
                releasePool()
            }
            var limit = GLint(0)
            glGetIntegerv(GLenum(GL_MAX_RECTANGLE_TEXTURE_SIZE), &limit)
            guard limit > 0, size.width <= limit, size.height <= limit,
                  let created = Pool(size: size) else { return false }
            pool = created
        }
        return true
    }

    private func makeSample(_ buffer: CVPixelBuffer) -> CMSampleBuffer? {
        if format == nil || !(format.map { CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: buffer) } ?? false) {
            var created: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer,
                                                               formatDescriptionOut: &created) == noErr else { return nil }
            format = created
        }
        guard let format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: format,
                                                       sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
              let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}
