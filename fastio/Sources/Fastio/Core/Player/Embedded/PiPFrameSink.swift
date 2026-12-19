import AVFoundation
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

/// Zero-copy frames for system PiP. mpv renders straight into an
/// IOSurface-backed pixel buffer (bound as a GL texture through a texture
/// cache), which is wrapped in a sample buffer and enqueued on an
/// AVSampleBufferDisplayLayer. No CPU copy, no readback, one render pass.
///
/// GL work happens only on the layer's draw thread with its CGL context
/// current; size changes come from the main thread and take effect on the
/// next frame. Exists only while PiP is active.
final class PiPFrameSink: @unchecked Sendable {
    let displayLayer = AVSampleBufferDisplayLayer()

    private let lock = NSLock()
    private var requested: (width: Int, height: Int)
    private var poolSize: (width: Int, height: Int) = (0, 0)
    private var pool: CVPixelBufferPool?
    private var cache: CVOpenGLTextureCache?
    private var cacheContext: CGLContextObj?
    private var fbo: GLuint = 0
    private var format: CMVideoFormatDescription?
    private var pressure = PiPBackPressure()
    private var torn = false

    init(width: Int, height: Int) {
        requested = (max(2, width), max(2, height))
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = CGColor(gray: 0, alpha: 1)
    }

    func resize(width: Int, height: Int) {
        lock.lock(); defer { lock.unlock() }
        requested = (max(2, width), max(2, height))
    }

    var stats: PiPBackPressure {
        lock.lock(); defer { lock.unlock() }
        return pressure
    }

    /// Draw thread, `cgl` current. `draw` renders into the bound FBO of the
    /// given size. Returns true when a frame was enqueued.
    @discardableResult
    func render(cgl: CGLContextObj, draw: (_ fbo: GLuint, _ width: Int, _ height: Int) -> Void) -> Bool {
        lock.lock()
        let size = requested
        let gone = torn
        lock.unlock()
        guard !gone else { return false }
        let renderer = displayLayer.sampleBufferRenderer
        if renderer.status == .failed { renderer.flush() }
        let ready = renderer.isReadyForMoreMediaData
        lock.lock()
        let admitted = pressure.admit(ready: ready)
        lock.unlock()
        guard admitted, prepare(cgl: cgl, size: size), let pool, let cache else { return false }

        var buffer: CVPixelBuffer?
        let aux = [kCVPixelBufferPoolAllocationThresholdKey: 3] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, aux, &buffer) == kCVReturnSuccess,
              let buffer else { return false }
        var texture: CVOpenGLTexture?
        guard CVOpenGLTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, &texture) == kCVReturnSuccess,
              let texture else { return false }
        let target = CVOpenGLTextureGetTarget(texture)
        let name = CVOpenGLTextureGetName(texture)

        var previous = GLint(0)
        glGetIntegerv(GLenum(GL_FRAMEBUFFER_BINDING), &previous)
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), fbo)
        glFramebufferTexture2D(GLenum(GL_FRAMEBUFFER), GLenum(GL_COLOR_ATTACHMENT0), target, name, 0)
        let complete = glCheckFramebufferStatus(GLenum(GL_FRAMEBUFFER)) == GLenum(GL_FRAMEBUFFER_COMPLETE)
        if complete {
            glViewport(0, 0, GLsizei(size.width), GLsizei(size.height))
            draw(fbo, size.width, size.height)
        }
        glFramebufferTexture2D(GLenum(GL_FRAMEBUFFER), GLenum(GL_COLOR_ATTACHMENT0), target, 0, 0)
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), GLuint(previous))
        // IOSurface writes become visible to other users after a flush.
        glFlush()
        CVOpenGLTextureCacheFlush(cache, 0)
        guard complete, let sample = makeSample(buffer) else { return false }
        renderer.enqueue(sample)
        return true
    }

    /// Draw thread, `cgl` current. Frees GL objects; later renders do nothing.
    func teardown(cgl: CGLContextObj?) {
        lock.lock()
        torn = true
        lock.unlock()
        if fbo != 0, cgl != nil { glDeleteFramebuffers(1, &fbo) }
        fbo = 0
        if let cache { CVOpenGLTextureCacheFlush(cache, 0) }
        cache = nil
        cacheContext = nil
        pool = nil
        format = nil
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    private func prepare(cgl: CGLContextObj, size: (width: Int, height: Int)) -> Bool {
        if cache == nil || cacheContext != cgl {
            var created: CVOpenGLTextureCache?
            guard let pf = CGLGetPixelFormat(cgl),
                  CVOpenGLTextureCacheCreate(nil, nil, cgl, pf, nil, &created) == kCVReturnSuccess else { return false }
            cache = created
            cacheContext = cgl
        }
        if fbo == 0 { glGenFramebuffers(1, &fbo) }
        if pool == nil || poolSize != size {
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: size.width,
                kCVPixelBufferHeightKey: size.height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                kCVPixelBufferOpenGLCompatibilityKey: true
            ]
            var created: CVPixelBufferPool?
            let poolAttributes = [kCVPixelBufferPoolMinimumBufferCountKey: 3] as CFDictionary
            guard CVPixelBufferPoolCreate(nil, poolAttributes, attributes as CFDictionary, &created) == kCVReturnSuccess
            else { return false }
            pool = created
            poolSize = size
            format = nil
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
