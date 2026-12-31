import AppKit
import CMPV
import Darwin
import Dispatch
import Foundation
import OpenGL
import OpenGL.GL3
import QuartzCore
import os

/// The caller owns the render gate and has made its CGL context current.
/// An unavailable output must still consume a queued frame or libmpv's
/// video output waits for a timeout. This path never produces a displayed
/// frame or invokes the renderer's presentation callback.
private func acknowledgePendingMPVFrame(_ context: OpaquePointer) {
    guard mpv_render_context_update(context) & UInt64(MPV_RENDER_UPDATE_FRAME.rawValue) != 0 else { return }
    var skip: Int32 = 1
    let status = withUnsafeMutablePointer(to: &skip) { value in
        var parameters = [
            mpv_render_param(type: MPV_RENDER_PARAM_SKIP_RENDERING, data: UnsafeMutableRawPointer(value)),
            mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil)
        ]
        return mpv_render_context_render(context, &parameters)
    }
    if status >= 0 { mpv_render_context_report_swap(context) }
}

/// Each renderer is single-use. The event thread and owner agree on the
/// instant at which commands and delayed events no longer belong to it.
final class EmbeddedPlaybackLifetime: @unchecked Sendable {
    private enum Phase { case idle, starting, running, retired }
    private let lock = NSLock()
    private var phase: Phase = .idle

    var isRunning: Bool { lock.withLock { phase == .running } }
    var isIdle: Bool { lock.withLock { phase == .idle } }
    var isStarting: Bool { lock.withLock { phase == .starting } }

    func reserveStart() -> Bool {
        lock.withLock {
            guard phase == .idle else { return false }
            phase = .starting
            return true
        }
    }

    @discardableResult
    func start() -> Bool {
        lock.withLock {
            guard phase == .starting || phase == .idle else { return false }
            phase = .running
            return true
        }
    }

    func retire() -> Bool {
        lock.withLock {
            guard phase == .running || phase == .starting else { return false }
            phase = .retired
            return true
        }
    }
}

/// One render context per player. Register and publish under the same short
/// lock so a first draw between the ready check and suspension cannot be lost.
/// A timeout or cancellation removes only that caller's continuation.
final class EmbeddedRendererReadiness: Sendable {
    private struct State: Sendable {
        var ready = false
        var stopped = false
        var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func wait(timeout: Duration = .seconds(3)) async -> Bool {
        let id = UUID()
        let ready = await withTaskCancellationHandler {
            var timer: Task<Void, Never>?
            defer { timer?.cancel() }
            return await withCheckedContinuation { (waiter: CheckedContinuation<Bool, Never>) in
                let immediate: Bool? = state.withLock { state in
                    guard !state.stopped, !Task.isCancelled else { return false }
                    if state.ready { return true }
                    guard timeout > .zero else { return false }
                    state.waiters[id] = waiter
                    return nil
                }
                if let immediate {
                    waiter.resume(returning: immediate)
                } else {
                    timer = Task { [weak self] in
                        do { try await Task.sleep(for: timeout) } catch { return }
                        self?.cancel(id)
                    }
                }
            }
        } onCancel: {
            self.cancel(id)
        }
        return ready && !Task.isCancelled && state.withLock { !$0.stopped }
    }

    private func cancel(_ id: UUID) {
        let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
        waiter?.resume(returning: false)
    }

    func signal() { finish(ready: true) }
    func stop() { finish(ready: false) }

    private func finish(ready: Bool) {
        let waiters = state.withLock { state -> [UUID: CheckedContinuation<Bool, Never>] in
            guard !state.stopped, !ready || !state.ready else { return [:] }
            state.ready = ready
            state.stopped = !ready
            defer { state.waiters.removeAll() }
            return state.waiters
        }
        for waiter in waiters.values { waiter.resume(returning: ready) }
    }
}

/// Only IPC handoff and initialization share this queue. Once mpv has bound
/// a known socket, its successor need not wait for any GL or decoder teardown.
final class EmbeddedIPCStartup: @unchecked Sendable {
    enum Result: Equatable, Sendable { case started, unavailable, failed, cancelled }

    private final class Coordinator: @unchecked Sendable {
        let queue = DispatchQueue(label: "com.fastio.embedded-mpv.startup", qos: .userInitiated,
                                  autoreleaseFrequency: .workItem)
        // Only accessed by the serialized startup and release operations.
        var owners: [String: ObjectIdentifier] = [:]
    }
    private static let coordinator = Coordinator()
    private let lock = NSLock()
    private let terminated = DispatchSemaphore(value: 0)
    private var path: String?
    private var captureUntil: TimeInterval = 0
    private var owned: IPCSocketIdentity?

    func run(_ operation: @escaping @Sendable () -> Result) async -> Result {
        await withCheckedContinuation { continuation in
            Self.coordinator.queue.async { continuation.resume(returning: operation()) }
        }
    }

    /// Called only from run. Never remove a regular file or another
    /// registered player's socket.
    func prepare(_ path: String) -> Bool {
        guard Self.coordinator.owners[path] == nil, lock.withLock({ self.path == nil }) else { return false }
        if let stale = IPCSocketIdentity.current(at: path) {
            guard stale.removeIfCurrent(at: path) else { return false }
        } else {
            var info = stat()
            guard lstat(path, &info) != 0, errno == ENOENT else { return false }
        }
        Self.coordinator.owners[path] = ObjectIdentifier(self)
        lock.withLock {
            self.path = path
            captureUntil = ProcessInfo.processInfo.systemUptime + IPCSocketIdentity.captureWindow
        }
        return true
    }

    /// mpv can return from initialization just before its listener binds.
    @discardableResult
    func capture() -> Bool {
        lock.withLock {
            guard owned == nil, let path, ProcessInfo.processInfo.systemUptime <= captureUntil else { return true }
            owned = IPCSocketIdentity.current(at: path)
            return owned != nil
        }
    }

    func relinquish() {
        Self.coordinator.queue.async { [self] in
            // An immediate close can precede the first event pump iteration.
            capture()
            guard let path = lock.withLock({ self.path }),
                  Self.coordinator.owners[path] == ObjectIdentifier(self) else { return }
            if lock.withLock({ self.owned == nil }) {
                // A cancellation during IPC startup must not permit another
                // bind until the old listener can no longer appear.
                terminated.wait()
            }
            let socket = lock.withLock {
                defer { self.path = nil; self.owned = nil }
                return self.owned
            }
            socket?.removeIfCurrent(at: path)
            Self.coordinator.owners[path] = nil
        }
    }

    func didTerminate() {
        // A listener can finish binding while mpv is shutting down. The
        // queue cannot hand this path on until this last capture is complete.
        capture()
        terminated.signal()
    }

    /// Once the last decoder and GL surface have drained, return free pages
    /// outside the presentation thread. An episode handover reuses them.
    static func trimWhenIdle() {
        coordinator.queue.asyncAfter(deadline: .now() + .milliseconds(400)) {
            guard coordinator.owners.isEmpty else { return }
            DispatchQueue.global(qos: .utility).async {
                _ = malloc_zone_pressure_relief(nil, 0)
            }
        }
    }
}

/// Only motion and activity are replaceable. Each queued drain owns a ticket
/// so a drain left over from a click cannot consume the next drag's position.
struct EmbeddedPointerBuffer: Sendable {
    struct Batch: Equatable, Sendable {
        struct Position: Equatable, Sendable {
            let x: Int
            let y: Int
        }

        var position: Position?
        var region: String?
        var activity = false
    }

    private var ticket: UInt64 = 0
    private var pending: Batch?
    private(set) var coalescedMoves: UInt64 = 0
    private(set) var coalescedActivity: UInt64 = 0

    mutating func offer(_ position: Batch.Position? = nil, region: String? = nil) -> UInt64? {
        let schedule = pending == nil
        if schedule {
            ticket &+= 1
            pending = Batch()
        }
        if let region {
            pending?.region = region
        } else if let position {
            if pending?.position != nil { coalescedMoves &+= 1 }
            pending?.position = position
        } else {
            if pending?.activity == true { coalescedActivity &+= 1 }
            pending?.activity = true
        }
        return schedule ? ticket : nil
    }

    mutating func drain(_ expected: UInt64) -> Batch? {
        guard expected == ticket else { return nil }
        return flush()
    }

    mutating func flush() -> Batch? {
        defer { pending = nil }
        return pending
    }
}

/// Property notifications travel in the opposite direction, from mpv's
/// event thread to AppKit. Coalesce only destinations, retaining a leave
/// between two visits even when both arrive before the main queue runs.
struct EmbeddedPreviewMailbox: Sendable {
    struct Batch: Equatable, Sendable {
        var clear = false
        var payload: String?
    }

    private var ticket: UInt64 = 0
    private var pending: Batch?
    private var lastID = 0
    private(set) var currentID: Int?

    mutating func offer(_ payload: String?) -> UInt64? {
        let request = ScenePreviewRequest(payload)
        if let request {
            guard request.id > lastID else { return nil }
            lastID = request.id
        }
        let schedule = pending == nil
        if schedule {
            ticket &+= 1
            pending = Batch()
        }
        currentID = request?.id
        if request == nil { pending?.clear = true }
        pending?.payload = request == nil ? nil : payload
        return schedule ? ticket : nil
    }

    mutating func drain(_ expected: UInt64) -> Batch? {
        guard ticket == expected else { return nil }
        defer { pending = nil }
        return pending
    }

    mutating func invalidate() {
        pending = nil
        currentID = nil
    }
}

/// In-process libmpv. All libmpv calls are serialized on `queue`; the event
/// pump is its own thread and only hands parsed values to the main actor.
final class EmbeddedMPV: @unchecked Sendable {
    struct Event {
        var name: String
        var value: Any?
        var atEOF = false
    }

    private let queue = DispatchQueue(label: "com.fastio.embedded-mpv", autoreleaseFrequency: .workItem)
    private let boundaries = PlaybackBoundaries.current
    private let pointerLock = NSLock()
    private var pointer = EmbeddedPointerBuffer()
    private var previews = EmbeddedPreviewMailbox()
    // Accessed only by the serial command queue.
    private var subtitleFont: ImportedSubtitleFont?
    private var proxyPackets = false
    private var handle: OpaquePointer?
    private let lifetime = EmbeddedPlaybackLifetime()
    private var eventThread: Thread?
    private let eventDone = DispatchSemaphore(value: 0)
    private let renderGate = RenderContextGate<CGLContextObj>()
    private let rendererReadiness = EmbeddedRendererReadiness()
    // Only touched inside the render gate. The display queue must not
    // synchronously call a client property setter while presenting a frame.
    private var firstDraw = true
    private var requestedVideoLead = "0.05"
    /// System PiP frames. nil whenever PiP is off: the draw path then pays
    /// one locked nil check and nothing else.
    private let pipLock = NSLock()
    private var nativeVideoLead = "0.006"
    private var windowSink: SampleBufferFrameSink?
    private var pipSink: PiPFrameSink?
    private var retiredSinks: [PiPFrameSink] = []
    private let startup = EmbeddedIPCStartup()

    var onEvent: (@MainActor (Event) -> Void)?
    @MainActor var onPreviewInvalidated: (@MainActor (SceneInterruption) -> Void)?
    @MainActor var onScene: (@MainActor (ScenePreviewRequest?, CGImage?) -> Void)?
    @MainActor var sceneVisible = true
    @MainActor weak var pointerView: EmbeddedPlayerView?
    var onUpdate: (() -> Void)?
    var onShutdown: (() -> Void)?
    var onFullscreenChanged: ((Bool) -> Void)?

    init() {
        renderGate.create = { [weak self] cgl in self?.makeRenderContext(cgl: cgl) }
        renderGate.free = { [weak self] context, cgl in
            guard let self, let cgl else { return }
            self.destroyRenderContext(context, cgl: cgl)
        }
        renderGate.render = { [weak self] context, width, height in
            guard let self else { return }
            // The first CA draw can create the context instead of prepare().
            // At this point the gate has already published its ready state.
            if self.firstDraw {
                self.firstDraw = false
                self.rendererReadiness.signal()
            }
            self.renderFrame(context, width: width, height: height)
        }
    }

    deinit {
        rendererReadiness.stop()
        // A normal stop retains the owner until the final queue item ends.
        // The last reference can be released on that queue itself.
        if lifetime.retire() {
            startup.relinquish()
            finishStop()
        }
    }

    func start(ipcPath: String, authenticated: Bool = false) async -> EmbeddedIPCStartup.Result {
        guard lifetime.reserveStart() else { return .cancelled }
        guard !Task.isCancelled else { stop(); return .cancelled }
        let result = await startup.run { [self] in
            queue.sync { initialize(ipcPath: ipcPath, authenticated: authenticated) }
        }
        // Cancellation can land during mpv_initialize, before an owner has
        // installed the event thread or taken responsibility for the handle.
        guard !Task.isCancelled else { stop(); return .cancelled }
        if result != .started { stop() }
        return result
    }

    private func initialize(ipcPath: String, authenticated: Bool) -> EmbeddedIPCStartup.Result {
        guard lifetime.isStarting, handle == nil else { return .cancelled }
        guard let created = mpv_create() else { return .unavailable }
        handle = created
        setOption("terminal", "no")
        setOption("config", "no")
        setOption("load-scripts", "no")
        setOption("input-default-bindings", "yes")
        setOption("input-vo-keyboard", "yes")
        setOption("idle", "yes")
        setOption("keep-open", "yes")
        setOption("vo", "libmpv")
        setOption("gpu-api", "opengl")
        setOption("hwdec", "auto-safe")
        // VideoToolbox schedules the actual hardware operations. Limit
        // software staging on that path only. The fallback decoder still
        // uses its usual automatic parallelism.
        setOption("hwdec-threads", "2")
        setOption("volume-max", "200")
        // A single radial pass avoids the extra full-width intermediate
        // surface of separable Lanczos at Retina presentation sizes.
        setOption("scale", "ewa_lanczossharp")
        // Subsampled video would otherwise inherit the full radial filter
        // for each chroma sample, even when reducing a 4K picture. The GPU
        // can interpolate chroma directly while reading the source planes.
        setOption("cscale", "bilinear")
        setOption("osd-level", "1")
        // libass does not inherit CoreText's process-local font registration.
        // Give the OSC the same bundled face used by the native controls.
        if let font = FontRegistrar.bundledResourceURL("JetBrainsSans-Regular", ext: "ttf"),
           font.deletingLastPathComponent().lastPathComponent == "Fonts" {
            setOption("osd-fonts-dir", font.deletingLastPathComponent().path)
        }
        setOption("input-ipc-server", ipcPath)
        if authenticated {
            setOption("stream-lavf-o", "max_redirects=0")
            setOption("demuxer-lavf-o", "max_redirects=0")
        }
        if !authenticated, let logPath = EmbeddedMPV.logPath { setOption("log-file", logPath) }
        guard lifetime.isStarting, startup.prepare(ipcPath), mpv_initialize(created) == 0 else {
            mpv_terminate_destroy(created)
            handle = nil
            return lifetime.isStarting ? .failed : .cancelled
        }
        startup.capture()
        observe("time-pos", MPV_FORMAT_DOUBLE)
        observe("duration", MPV_FORMAT_DOUBLE)
        observe("pause", MPV_FORMAT_FLAG)
        observe("speed", MPV_FORMAT_DOUBLE)
        observe("volume", MPV_FORMAT_DOUBLE)
        observe("mute", MPV_FORMAT_FLAG)
        observe("container-fps", MPV_FORMAT_DOUBLE)
        observe("width", MPV_FORMAT_DOUBLE)
        observe("height", MPV_FORMAT_DOUBLE)
        observe("video-format", MPV_FORMAT_STRING)
        observe("audio-codec-name", MPV_FORMAT_STRING)
        observe("audio-params/hr-channels", MPV_FORMAT_STRING)
        observe("eof-reached", MPV_FORMAT_FLAG)
        observe("paused-for-cache", MPV_FORMAT_FLAG)
        observe("demuxer-cache-duration", MPV_FORMAT_DOUBLE)
        if boundaries != nil { observe("chapter-list", MPV_FORMAT_NODE) }
        observe("cache-buffering-state", MPV_FORMAT_DOUBLE)
        observe("core-idle", MPV_FORMAT_FLAG)
        observe("seeking", MPV_FORMAT_FLAG)
        observe("aid", MPV_FORMAT_STRING)
        observe("sid", MPV_FORMAT_STRING)
        observe("fullscreen", MPV_FORMAT_FLAG)
        observe("video-out-params/aspect", MPV_FORMAT_DOUBLE)
        observe("video-out-params", MPV_FORMAT_NODE)
        observe("video-params/aspect", MPV_FORMAT_DOUBLE)
        observe("user-data/fastio-next", MPV_FORMAT_STRING)
        observe("user-data/fastio-next-still", MPV_FORMAT_STRING)
        observe("user-data/fastio-scene-preview", MPV_FORMAT_STRING)
        observe("user-data/fastio-build-paused", MPV_FORMAT_STRING)
        observe("user-data/fastio-party-input", MPV_FORMAT_STRING)
        observe("user-data/fastio-osc-visible", MPV_FORMAT_FLAG)
        observe("user-data/fastio-osc-opacity", MPV_FORMAT_DOUBLE)
        observe("user-data/fastio-rail", MPV_FORMAT_STRING)
        observe("user-data/fastio-skip-prompt", MPV_FORMAT_STRING)
        observe("user-data/fastio-skip-available", MPV_FORMAT_STRING)
        observe("user-data/fastio-desktop-sheet", MPV_FORMAT_STRING)
        observe("user-data/fastio-chapters", MPV_FORMAT_STRING)
        observe("user-data/fastio-source", MPV_FORMAT_STRING)
        observe("user-data/fastio-fullscreen", MPV_FORMAT_STRING)
        observe("user-data/fastio-sub-style", MPV_FORMAT_STRING)
        observe("user-data/fastio-menu", MPV_FORMAT_STRING)
        guard lifetime.start() else {
            mpv_terminate_destroy(created)
            handle = nil
            return .cancelled
        }
        return .started
    }

    /// Leave the first property notifications queued until the new session
    /// and its overlay have installed their event and fullscreen callbacks.
    func startEvents() {
        queue.async { [self] in
            guard lifetime.isRunning, eventThread == nil else { return }
            eventThread = Thread { [weak self, eventDone] in
                guard let self else { eventDone.signal(); return }
                defer { self.eventDone.signal() }
                self.pump()
            }
            eventThread?.name = "com.fastio.embedded-mpv.events"
            eventThread?.start()
        }
    }

    /// Prepare independently of AppKit and the command queue. Do not admit
    /// window draws until we hold the CGL lock. An early display attempt
    /// would otherwise mistake an unprepared renderer for a failed output.
    func attach(layer: EmbeddedGLLayer) {
        guard lifetime.isRunning else { return }
        pipLock.withLock { windowSink = layer.windowSink }
        guard layer.ownContext != nil else {
            // Core Animation supplies the context on the first draw.
            renderGate.attach(keepingAlive: layer)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [self, layer] in
            guard lifetime.isRunning, let cgl = layer.ownContext else { return }
            defer { if lifetime.isRunning { onUpdate?() } }
            guard CGLLockContext(cgl) == kCGLNoError else {
                renderGate.attach(keepingAlive: layer)
                return
            }
            defer { CGLUnlockContext(cgl) }
            renderGate.attach(keepingAlive: layer)
            let previous = CGLGetCurrentContext()
            guard lifetime.isRunning, CGLSetCurrentContext(cgl) == kCGLNoError else { return }
            defer { CGLSetCurrentContext(previous) }
            if renderGate.prepare(cgl: cgl) { rendererReadiness.signal() }
        }
    }

    /// True once the render context exists.
    var rendererReady: Bool { lifetime.isRunning && renderGate.isReady }

    func waitForRenderer(timeout: Duration = .seconds(3)) async -> Bool {
        guard lifetime.isRunning, !Task.isCancelled else { return false }
        if rendererReady { return true }
        guard await rendererReadiness.wait(timeout: timeout) else { return false }
        return !Task.isCancelled && rendererReady
    }

    /// Draws one frame on Core Animation's thread with `cgl` already current.
    /// The first call creates the render context.
    func draw(inCGLContext cgl: CGLContextObj, width: Int, height: Int) {
        renderGate.draw(cgl: cgl, width: width, height: height)
    }

    /// Render into a reusable, window-sized IOSurface on the display queue.
    /// The lock order matches layer draws and PiP. No video data crosses
    /// the main actor, and a slow consumer cannot grow the pool.
    func drawWindowFrame(cgl: CGLContextObj, sink: SampleBufferFrameSink) -> SampleBufferFrameSink.Result {
        guard lifetime.isRunning, CGLLockContext(cgl) == kCGLNoError else { return .unavailable }
        defer { CGLUnlockContext(cgl) }
        let previous = CGLGetCurrentContext()
        guard CGLSetCurrentContext(cgl) == kCGLNoError else { return .unavailable }
        defer { CGLSetCurrentContext(previous) }
        var result = SampleBufferFrameSink.Result.unavailable
        renderGate.withContext(for: cgl) { context in
            let lead = pipLock.withLock { pipSink == nil ? nativeVideoLead : nil }
            guard lifetime.isRunning, let lead else { result = .busy; return }
            result = sink.renderStatus(cgl: cgl, windowContext: context) { fbo, width, height in
                self.renderFrame(context, fbo: GLint(fbo), width: width, height: height, flip: false)
            }
            if result == .enqueued { setVideoLead(sink.windowSurface?.isPresenting == true ? lead : "0.05") }
        }
        return result
    }

    /// Keep the pool alive until the display queue can retire its GL objects.
    /// The regular PiP retirement path drains the queue at the next redraw.
    func retireWindowSink(_ sink: SampleBufferFrameSink) {
        pipLock.withLock {
            guard windowSink === sink else { return }
            retiredSinks.append(sink)
            windowSink = nil
        }
    }

    /// Only called on the display queue after CA declined both attempts.
    /// A late draw, a replacement frame or a PiP switch cancels the fallback.
    func acknowledgeUndrawnFrame(cgl: CGLContextObj, ifPending: () -> Bool) {
        guard lifetime.isRunning, CGLLockContext(cgl) == kCGLNoError else { return }
        defer { CGLUnlockContext(cgl) }
        let previous = CGLGetCurrentContext()
        guard CGLSetCurrentContext(cgl) == kCGLNoError else { return }
        defer { CGLSetCurrentContext(previous) }
        renderGate.withContext(for: cgl) { context in
            guard lifetime.isRunning, !needsPictureInPictureDraw, ifPending() else { return }
            acknowledgePendingMPVFrame(context)
        }
    }

    // MARK: System Picture in Picture

    /// Main thread. Installs (or with nil removes) the PiP frame sink and asks
    /// for a frame so the change takes effect at once. A removed sink is torn
    /// down on the draw thread, which owns its GL objects.
    func setPictureInPictureSink(_ sink: PiPFrameSink?) {
        pipLock.lock()
        if let old = pipSink, old !== sink { retiredSinks.append(old) }
        pipSink = sink
        pipLock.unlock()
        onUpdate?()
    }

    /// True while frames go to system PiP instead of the window layer.
    var isPictureInPictureActive: Bool {
        pipLock.lock(); defer { pipLock.unlock() }
        return pipSink != nil
    }

    /// Wants the draw thread: a PiP frame or a pending sink teardown.
    var needsPictureInPictureDraw: Bool {
        pipLock.lock(); defer { pipLock.unlock() }
        return pipSink != nil || !retiredSinks.isEmpty
    }

    /// The layer's draw queue, instead of a layer display, while PiP is
    /// active (the window is hidden then, so the layer may never draw). One
    /// render pass, into the PiP buffer only, under the same gate as draws.
    func drawPictureInPicture(cgl: CGLContextObj) {
        CGLLockContext(cgl)
        let previous = CGLGetCurrentContext()
        CGLSetCurrentContext(cgl)
        defer { CGLSetCurrentContext(previous); CGLUnlockContext(cgl) }
        pipLock.lock()
        let retired = retiredSinks
        retiredSinks.removeAll()
        let sink = pipSink
        pipLock.unlock()
        retired.forEach { $0.teardown(cgl: cgl) }
        guard let sink else { return }
        renderGate.withContext { context in
            var rendered = false
            sink.render(cgl: cgl) { fbo, width, height in
                self.renderFrame(context, fbo: GLint(fbo), width: width, height: height, flip: false)
                rendered = true
            }
            // renderFrame already reports the swap, even if AVKit subsequently
            // declines the sample. Only acknowledge an undrawn frame here.
            if !rendered { acknowledgePendingMPVFrame(context) }
        }
    }

    /// True only while draws are wanted: attached and not yet stopped.
    var canDraw: Bool { renderGate.acceptsDraws }

    // MARK: Render context

    /// Direct presentation does not need the normal 50 ms shader lead.
    /// Asking for a new frame that early can fill the display queue before
    /// the previous 24 fps frame has left it, causing a retry on every draw.
    private func setVideoLead(_ value: String) {
        guard requestedVideoLead != value else { return }
        requestedVideoLead = value
        setProperty("video-timing-offset", value)
    }

    /// Runs on the layer's draw thread with `cgl` current, which is exactly
    /// what `mpv_render_context_create` requires (its first GL call is
    /// `glGetString`).
    private func makeRenderContext(cgl: CGLContextObj) -> OpaquePointer? {
        guard let handle else { return nil }
        var initParams = mpv_opengl_init_params(
            get_proc_address: EmbeddedMPV.getProcAddress,
            get_proc_address_ctx: nil
        )
        let api = strdup("opengl")!
        defer { free(api) }
        var context: OpaquePointer?
        let status = withUnsafeMutablePointer(to: &initParams) { initPointer -> Int32 in
            var params = [
                mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: UnsafeMutableRawPointer(api)),
                mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, data: UnsafeMutableRawPointer(initPointer)),
                mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil)
            ]
            return mpv_render_context_create(&context, handle, &params)
        }
        guard status >= 0, let created = context else { return nil }
        mpv_render_context_set_update_callback(created, EmbeddedMPV.updateCallback,
                                               Unmanaged.passUnretained(self).toOpaque())
        return created
    }

    /// Frees with the creating CGL context current, as the render API
    /// requires. The gate guarantees no draw is in flight.
    private func destroyRenderContext(_ context: OpaquePointer, cgl: CGLContextObj) {
        CGLLockContext(cgl)
        let previous = CGLGetCurrentContext()
        CGLSetCurrentContext(cgl)
        pipLock.lock()
        let sinks = retiredSinks + [pipSink, windowSink].compactMap { $0 }
        retiredSinks.removeAll()
        pipSink = nil
        windowSink = nil
        pipLock.unlock()
        sinks.forEach { $0.teardown(cgl: cgl) }
        mpv_render_context_set_update_callback(context, EmbeddedMPV.noopUpdate, nil)
        mpv_render_context_free(context)
        CGLSetCurrentContext(previous)
        CGLUnlockContext(cgl)
    }

    private func renderFrame(_ context: OpaquePointer, width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        var fbo = GLint(0)
        glGetIntegerv(GLenum(GL_FRAMEBUFFER_BINDING), &fbo)
        glViewport(0, 0, GLsizei(width), GLsizei(height))
        renderFrame(context, fbo: fbo, width: width, height: height, flip: true)
    }

    /// `flip` is for the window's default framebuffer (origin bottom-left).
    /// An IOSurface texture is read top row first, so PiP renders unflipped.
    private func renderFrame(_ context: OpaquePointer, fbo: GLint, width: Int, height: Int, flip flipped: Bool) {
        setVideoLead("0.05")
        var fboInfo = mpv_opengl_fbo(fbo: Int32(fbo), w: Int32(width), h: Int32(height), internal_format: 0)
        var flip: Int32 = flipped ? 1 : 0
        withUnsafeMutablePointer(to: &fboInfo) { fboPointer in
            withUnsafeMutablePointer(to: &flip) { flipPointer in
                var params = [
                    mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_FBO,
                                     data: UnsafeMutableRawPointer(fboPointer)),
                    mpv_render_param(type: MPV_RENDER_PARAM_FLIP_Y,
                                     data: UnsafeMutableRawPointer(flipPointer)),
                    mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil)
                ]
                mpv_render_context_render(context, &params)
            }
        }
        mpv_render_context_report_swap(context)
    }

    func command(_ arguments: [String]) {
        if arguments.count == 3, arguments[0] == "mouse", let x = Int(arguments[1]), let y = Int(arguments[2]) {
            mouseMoved(x: x, y: y)
            return
        }
        switch arguments.first {
        case "keydown", "keyup", "keypress", "mouse":
            orderedInput(arguments)
            return
        default: break
        }
        queue.async { [weak self] in
            guard let self, self.lifetime.isRunning, let handle = self.handle else { return }
            EmbeddedMPV.runCommand(handle, arguments)
        }
    }

    func setProperty(_ name: String, _ value: String) {
        if name == "user-data/fastio-native-hover", value == "inside" || value == "button" {
            offerPointer(nil, region: value)
            return
        }
        queue.async { [weak self] in
            guard let self, self.lifetime.isRunning, let handle = self.handle else { return }
            // Adaptive reserve updates (including a restore on seek) must
            // respect this file's byte ceiling. Smaller limits still win.
            let setting = self.proxyPackets ? Self.proxyPacketValue(name, value) : value
            _ = mpv_set_property_string(handle, name, setting)
        }
    }

    /// Change the libass directory and face in one queue turn. A failed
    /// change restores the last accepted face without reloading the movie
    /// or re-fetching an external subtitle.
    func applySubtitleFont(_ next: ImportedSubtitleFont?) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self, self.lifetime.isRunning, let handle = self.handle else {
                    continuation.resume(returning: false)
                    return
                }
                let applied = ImportedSubtitleFont.apply(from: self.subtitleFont, to: next) { change in
                    mpv_set_property_string(handle, change.name, change.value) >= 0
                }
                if applied { self.subtitleFont = next }
                continuation.resume(returning: applied)
            }
        }
    }

    func scriptMessage(_ name: String, _ body: String) {
        if name == "fastio-skip" { boundaries?.setSkipSegments(body) }
        if name == "fastio-activity", body.isEmpty {
            offerPointer(nil)
            return
        }
        if name == "fastio-pointer-entered" || name == "fastio-pointer-left" || name == "fastio-trackpad-step" {
            orderedInput(["script-message", name, body])
            return
        }
        command(["script-message", name, body])
    }

    /// Check once more on the command queue. A leave, resize, or newer
    /// request can arrive after Swift decoded the image but before mpv runs.
    func isCurrentScene(_ id: Int) -> Bool {
        pointerLock.withLock { previews.currentID == id }
    }

    // Pixel data and tracking stay entirely in AppKit. Only diagnostics
    // are sent back to mpv, once per resolved destination.
    func reportScene(id: Int, timing: String) {
        queue.async { [weak self] in
            guard let self, self.lifetime.isRunning, let handle = self.handle,
                  self.isCurrentScene(id) else { return }
            _ = mpv_set_property_string(handle, "user-data/fastio-preview-timing", timing)
        }
    }

    /// Query only while buffering. Observing cache-speed continuously would
    /// wake the AppKit overlay even during normal playback.
    func isReceivingData() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                var bytesPerSecond: Int64 = 0
                let reading = self?.handle.map {
                    mpv_get_property($0, "cache-speed", MPV_FORMAT_INT64, &bytesPerSecond)
                }
                continuation.resume(returning: reading == 0 && bytesPerSecond > 0)
            }
        }
    }

    func requestChromePresentation() {
        queue.async { [weak self] in
            guard let self, self.lifetime.isRunning, let handle = self.handle else { return }
            var visible: Int32 = 0
            var opacity: Double = 0
            if mpv_get_property(handle, "user-data/fastio-osc-visible", MPV_FORMAT_FLAG, &visible) == 0 {
                self.emit("user-data/fastio-osc-visible", visible != 0)
            }
            if mpv_get_property(handle, "user-data/fastio-osc-opacity", MPV_FORMAT_DOUBLE, &opacity) == 0 {
                self.emit("user-data/fastio-osc-opacity", opacity)
            }
        }
    }

    func stop() {
        guard lifetime.retire() else { return }
        rendererReadiness.stop()
        discardHover()
        // Relinquish the path before another episode can bind it. The pump
        // must never capture a replacement player's socket on its last turn.
        startup.relinquish()
        // Draining the last draw and releasing its CGL context can take
        // hundreds of milliseconds. Keep this player and its layer alive
        // without blocking AppKit or the next session.
        queue.async { [self] in finishStop() }
    }

    private func finishStop() {
        defer { startup.didTerminate() }
        guard let handle else { return }
        mpv_wakeup(handle)
        commandDirect(["stop"])
        // Wait off-main for any property read before freeing its handle.
        if eventThread != nil { eventDone.wait() }
        renderGate.stop()
        mpv_terminate_destroy(handle)
        self.handle = nil
        EmbeddedIPCStartup.trimWhenIdle()
    }

    // MARK: Plumbing

    private func setOption(_ name: String, _ value: String) {
        guard let handle else { return }
        _ = mpv_set_option_string(handle, name, value)
    }

    private func observe(_ name: String, _ format: mpv_format) {
        guard let handle else { return }
        _ = mpv_observe_property(handle, 0, name, format)
    }

    private func commandDirect(_ arguments: [String]) {
        guard let handle else { return }
        _ = EmbeddedMPV.runCommand(handle, arguments)
    }

    /// `mpv_command` takes `const char **`: build the const pointer array it
    /// expects while keeping the strdup'd buffers alive for the call.
    @discardableResult
    static func runCommand(_ handle: OpaquePointer, _ arguments: [String],
                           result: UnsafeMutablePointer<mpv_node>? = nil) -> Int32 {
        var strings = arguments.map { strdup($0) }
        strings.append(nil)
        defer { for pointer in strings { free(pointer) } }
        var args = strings.map { pointer in pointer.map { UnsafePointer<CChar>($0) } }
        if let result { return mpv_command_ret(handle, &args, result) }
        return mpv_command(handle, &args)
    }

    /// Resolve GL entry points from the OpenGL framework itself instead of the
    /// global symbol table, and return nil (never a garbage pointer) for an
    /// unknown or empty name.
    // This immutable dlopen handle lives for the process lifetime. Callbacks
    // only perform thread-safe symbol lookups and never close the handle.
    nonisolated(unsafe) private static let openGLFramework: UnsafeMutableRawPointer? = {
        dlopen("/System/Library/Frameworks/OpenGL.framework/OpenGL", RTLD_LAZY | RTLD_LOCAL)
    }()

    private static let getProcAddress:
        @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> UnsafeMutableRawPointer? = { _, name in
        guard let name, name.pointee != 0, let framework = EmbeddedMPV.openGLFramework else { return nil }
        return dlsym(framework, name)
    }

    private static let updateCallback: mpv_render_update_fn = { context in
        guard let context else { return }
        let mpv = Unmanaged<EmbeddedMPV>.fromOpaque(context).takeUnretainedValue()
        // Called on mpv's render thread. onUpdate only schedules a draw on
        // the layer's own queue; it never calls back into mpv here.
        mpv.onUpdate?()
    }

    /// ~/Library/Application Support/fastio/embedded-mpv.log, rewritten on
    /// every start. The external player had a log; the embedded one had none.
    static let logPath: String? = {
        let dir = StoreLocation.directory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("embedded-mpv.log").path
    }()

    private static let noopUpdate: mpv_render_update_fn = { _ in }

    /// Only the exact endpoint served by nvp qualifies for proxy policy.
    static func proxyPort(_ url: String) -> Int? {
        guard let port = URLComponents(string: url)?.port, (1...65535).contains(port),
              url == "http://127.0.0.1:\(port)/stream" else { return nil }
        return port
    }

    static func streamLavfOptions(url: String, proxyMemory: EmbeddedPlaybackMemory?) -> String? {
        guard proxyMemory != nil, proxyPort(url) != nil else { return nil }
        return "reconnect=0,reconnect_streamed=0,max_redirects=0"
    }

    private static let proxyPacketLimits = [("demuxer-max-bytes", 32), ("demuxer-max-back-bytes", 12)]

    static func proxyPacketValue(_ name: String, _ value: String) -> String {
        guard let (_, limit) = proxyPacketLimits.first(where: { $0.0 == name }),
              value.hasSuffix("MiB"), let mib = Int(value.dropLast(3)) else { return value }
        return "\(min(mib, limit))MiB"
    }

    /// Constrain explicit per-file byte limits before quoting the nested
    /// lavf options. Direct and unowned URLs pass through unchanged.
    static func loadCommand(url: String, start: Double, proxyMemory: EmbeddedPlaybackMemory?, supplyBps: Double?) -> [String] {
        var args = EmbeddedPlaybackMemory.loadCommand(url: url, start: start, proxyMemory: proxyMemory,
                                                      supplyBps: supplyBps)
        guard let lavf = streamLavfOptions(url: url, proxyMemory: proxyMemory) else { return args }
        var options: [String] = []
        if args.count == 5 {
            options = args.removeLast().split(separator: ",").map { option in
                let pair = option.split(separator: "=", maxSplits: 1)
                guard pair.count == 2 else { return String(option) }
                let name = String(pair[0])
                return name + "=" + proxyPacketValue(name, String(pair[1]))
            }
        } else {
            args.append("-1")
        }
        options.append("stream-lavf-o=\"\(lavf)\"")
        args.append(options.joined(separator: ","))
        return args
    }

    /// nvp owns the long contiguous window. Bound the second copy even if
    /// size or duration was missing, without enlarging a low-bitrate queue.
    /// Keep the options file-local so a later direct load gets mpv defaults.
    static func playbackLoad(url: String, start: Double, proxyMemory: EmbeddedPlaybackMemory?,
                             supplyBps: Double?) -> (command: [String], proxy: Bool) {
        var args = loadCommand(url: url, start: start, proxyMemory: proxyMemory, supplyBps: supplyBps)
        guard streamLavfOptions(url: url, proxyMemory: proxyMemory) != nil else { return (args, false) }
        // We handle eof-reached ourselves. Keep the viewer's pause state
        // through a failed seek, so recovery never needs to force unpause.
        args[4] += ",keep-open-pause=no"
        for (name, limit) in proxyPacketLimits where !args[4].contains(name + "=") {
            args[4] += ",\(name)=\(limit)MiB"
        }
        return (args, true)
    }

    func loadFile(url: String, start: Double, proxyMemory: EmbeddedPlaybackMemory? = nil, supplyBps: Double? = nil) {
        guard rendererReady else { return }
        let load = Self.playbackLoad(url: url, start: start, proxyMemory: proxyMemory, supplyBps: supplyBps)
        queue.async { [weak self] in
            guard let self, self.lifetime.isRunning, let handle = self.handle else { return }
            self.proxyPackets = load.proxy
            Self.runCommand(handle, load.command)
        }
    }

    func quit() { command(["quit"]) }

    // MARK: Event pump

    /// Accessed only on this player's event thread.
    private var awaitingVideoParams = false
    private var readStartupOutput = false

    private func pump() {
        guard let handle else { return }
        var socketSettled = false
        while lifetime.isRunning {
            if !socketSettled { socketSettled = startup.capture() }
            // Once the socket has bound we need no timeout. stop() calls
            // mpv_wakeup before joining this thread, even while paused.
            guard let event = mpv_wait_event(handle, socketSettled ? -1 : 0.1) else { continue }
            let id = event.pointee.event_id
            if id == MPV_EVENT_NONE { continue }
            if id == MPV_EVENT_SHUTDOWN {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.lifetime.isRunning else { return }
                    self.onShutdown?()
                }
                return
            }
            // This Thread outlives all frames. Drain bridged temporaries
            // without holding an autorelease pool across the next wait.
            autoreleasepool {
                if id == MPV_EVENT_PROPERTY_CHANGE {
                    handleProperty(event.pointee)
                } else if id == MPV_EVENT_END_FILE {
                    handleEndFile(event.pointee)
                } else if id == MPV_EVENT_START_FILE {
                    awaitingVideoParams = true
                    readStartupOutput = false
                    pipLock.withLock { windowSink }?.setWindowSource(nil)
                } else if id == MPV_EVENT_FILE_LOADED {
                    if awaitingVideoParams, !readStartupOutput, let sink = pipLock.withLock({ windowSink }) {
                        sink.setWindowSource(WindowVideoRaster.initialTrack(handle))
                    }
                    emit("file-loaded", nil)
                } else if id == MPV_EVENT_VIDEO_RECONFIG, awaitingVideoParams, !readStartupOutput,
                          let sink = pipLock.withLock({ windowSink }) {
                    readStartupOutput = true
                    sink.setWindowSource(WindowVideoRaster.initialOutput(handle))
                } else if id == MPV_EVENT_SEEK || id == MPV_EVENT_PLAYBACK_RESTART {
                    // Observed time-pos can trail both events. Read mpv's
                    // absolute seek destination here, then its actual landing
                    // on restart. Never substitute the preceding playhead.
                    var seconds = Double.nan
                    let result = mpv_get_property(handle, "time-pos", MPV_FORMAT_DOUBLE, &seconds)
                    // keep-open can report a restart with both streams at EOF,
                    // then issue its own seek to the last frame. The observed
                    // EOF notification can trail both of these events.
                    var eof: Int32 = 0
                    let atEOF = mpv_get_property(handle, "eof-reached", MPV_FORMAT_FLAG, &eof) >= 0 && eof != 0
                    emit(id == MPV_EVENT_SEEK ? "seek" : "playback-restart",
                         result >= 0 && seconds.isFinite && seconds >= 0 ? seconds : nil, atEOF: atEOF)
                }
            }
        }
    }

    /// mpv owns the node only during this callback. Copy the two fields we
    /// need here rather than waiting for Lua or a visible chapter menu.
    private static func chapters(_ node: mpv_node) -> [NuvioPlayerChapter] {
        guard node.format == MPV_FORMAT_NODE_ARRAY, let list = node.u.list?.pointee,
              list.num > 0, let entries = list.values else { return [] }
        return (0..<min(Int(list.num), 4096)).compactMap { index in
            let entry = entries[index]
            guard entry.format == MPV_FORMAT_NODE_MAP, let map = entry.u.list?.pointee,
                  map.num > 0, let keys = map.keys, let values = map.values else { return nil }
            var time: Double?
            var title: String?
            for i in 0..<Int(map.num) {
                guard let key = keys[i] else { continue }
                let value = values[i]
                switch String(cString: key) {
                case "time" where value.format == MPV_FORMAT_DOUBLE: time = value.u.double_
                case "time" where value.format == MPV_FORMAT_INT64: time = Double(value.u.int64)
                case "title" where value.format == MPV_FORMAT_STRING:
                    if let text = value.u.string { title = String(cString: text) }
                default: break
                }
            }
            return time.map { NuvioPlayerChapter(time: $0, title: title) }
        }
    }

    private func handleProperty(_ event: mpv_event) {
        guard let raw = event.data else { return }
        let property = raw.assumingMemoryBound(to: mpv_event_property.self).pointee
        guard let name = property.name.map({ String(cString: $0) }) else { return }
        if name == "chapter-list" {
            let node = property.format == MPV_FORMAT_NODE
                ? property.data?.assumingMemoryBound(to: mpv_node.self).pointee : nil
            boundaries?.setChapters(node.map(Self.chapters) ?? [])
            return
        }
        if name == "video-out-params" {
            let node = property.format == MPV_FORMAT_NODE
                ? property.data?.assumingMemoryBound(to: mpv_node.self).pointee : nil
            if node == nil && awaitingVideoParams { return }
            awaitingVideoParams = false
            let source = node.flatMap { WindowVideoRaster(parameters: $0) }
            pipLock.withLock { windowSink }?.setWindowSource(source)
            return
        }
        var value: (any Sendable)?
        switch property.format {
        case MPV_FORMAT_DOUBLE:
            value = property.data?.assumingMemoryBound(to: Double.self).pointee
        case MPV_FORMAT_FLAG:
            value = (property.data?.assumingMemoryBound(to: Int32.self).pointee ?? 0) != 0
        case MPV_FORMAT_STRING:
            if let pointer = property.data?.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee {
                let text = String(cString: pointer)
                value = name.hasPrefix("user-data/") ? Self.unquoteUserData(text) : text
            }
        default:
            break
        }
        if name == "container-fps" {
            pipLock.withLock { nativeVideoLead = WindowVideoSurface.lead(for: value as? Double) }
            return
        }
        if name == "demuxer-cache-duration" { boundaries?.observePackets(value as? Double) }
        if name == "seeking" { boundaries?.seeking(value as? Bool ?? false) }
        if name == "fullscreen", let flag = value as? Bool {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.lifetime.isRunning else { return }
                self.onFullscreenChanged?(flag)
            }
        }
        emit(name, value)
    }

    /// user-data values are JSON nodes: text that isn't JSON ("play",
    /// "1.00|0|0.00") is stored as a string and reads back quoted. Objects
    /// and numbers come back as JSON text and are left alone.
    static func unquoteUserData(_ text: String) -> String {
        guard text.count >= 2, text.hasPrefix("\""), text.hasSuffix("\""),
              let data = text.data(using: .utf8),
              let decoded = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? String
        else { return text }
        return decoded
    }

    private func handleEndFile(_ event: mpv_event) {
        guard let raw = event.data else { return }
        let end = raw.assumingMemoryBound(to: mpv_event_end_file.self).pointee
        let reason: String
        switch end.reason {
        case MPV_END_FILE_REASON_EOF: reason = "eof"
        case MPV_END_FILE_REASON_STOP: reason = "stop"
        case MPV_END_FILE_REASON_QUIT: reason = "quit"
        case MPV_END_FILE_REASON_ERROR: reason = "error"
        case MPV_END_FILE_REASON_REDIRECT: reason = "redirect"
        default: reason = "unknown"
        }
        emit("end-file", reason)
    }

    private func emit(_ name: String, _ value: (any Sendable)?, atEOF: Bool = false) {
        if name == "user-data/fastio-scene-preview" {
            guard let ticket = pointerLock.withLock({ previews.offer(value as? String) }) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.lifetime.isRunning,
                      let batch = self.pointerLock.withLock({ self.previews.drain(ticket) }) else { return }
                if batch.clear { self.onEvent?(Event(name: name, value: "")) }
                if let payload = batch.payload { self.onEvent?(Event(name: name, value: payload)) }
            }
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lifetime.isRunning else { return }
            self.onEvent?(Event(name: name, value: value, atEOF: atEOF))
        }
    }

    // MARK: Input

    func keyDown(_ event: NSEvent) {
        if let chord = PlayerShortcuts.chord(for: event) {
            command(["keypress", PlayerShortcuts.mpvKey(chord)])
            return
        }
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return }
        let key: String
        switch event.keyCode {
        case 53: key = "ESC"
        case 49: key = "SPACE"
        case 36, 76: key = "ENTER"
        case 51: key = "BS"
        case 123: key = "LEFT"
        case 124: key = "RIGHT"
        case 125: key = "DOWN"
        case 126: key = "UP"
        default:
            guard let characters = event.charactersIgnoringModifiers, !characters.isEmpty else { return }
            key = characters
        }
        command(["keypress", key])
    }

    /// mpv's `mouse` command takes OSD pixels, which are the render size.
    func mouseMoved(x: Int, y: Int) {
        offerPointer(.init(x: x, y: y))
    }

    private func offerPointer(_ position: EmbeddedPointerBuffer.Batch.Position?, region: String? = nil) {
        pointerLock.withLock {
            guard let ticket = pointer.offer(position, region: region) else { return }
            queue.async { [weak self] in
                guard let self, self.lifetime.isRunning else { return }
                let batch = self.pointerLock.withLock { self.pointer.drain(ticket) }
                self.deliverPointer(batch)
            }
        }
    }

    /// Seal the position and enqueue the edge under the same lock. No libmpv
    /// call holds this lock, even when the command queue is backed up.
    private func orderedInput(_ command: [String]) {
        pointerLock.withLock {
            let batch = pointer.flush()
            queue.async { [weak self] in
                guard let self, self.lifetime.isRunning else { return }
                self.deliverPointer(batch)
                self.commandDirect(command)
            }
        }
    }

    private func deliverPointer(_ batch: EmbeddedPointerBuffer.Batch?) {
        guard let batch else { return }
        if let region = batch.region, let handle {
            _ = mpv_set_property_string(handle, "user-data/fastio-native-hover", region)
        }
        if let point = batch.position {
            commandDirect(["mouse", String(point.x), String(point.y)])
        }
        if batch.activity { commandDirect(["script-message", "fastio-activity", ""]) }
    }

    var pointerCounts: (moves: UInt64, activity: UInt64) {
        pointerLock.withLock { (pointer.coalescedMoves, pointer.coalescedActivity) }
    }

    func discardHover() {
        pointerLock.withLock {
            _ = pointer.flush()
            previews.invalidate()
        }
    }

    @MainActor func invalidateHover(_ reason: SceneInterruption = .leave) {
        discardHover()
        onPreviewInvalidated?(reason)
    }

    /// Press and release are separate so the OSC sees a drag on the seek bar
    /// and mpv can detect double clicks. `mouse x y 0` would click twice.
    @MainActor func mouseButton(_ name: String, down: Bool) {
        // EmbeddedPlayerView sends left-button coordinates itself. A right
        // click or release can arrive without any preceding mouseMoved.
        if name == "MBTN_RIGHT", let view = pointerView, let window = view.window,
           let event = NSApp?.currentEvent, event.window === window,
           event.type == (down ? .rightMouseDown : .rightMouseUp) {
            view.sendMouse(event)
        }
        orderedInput([down ? "keydown" : "keyup", name])
    }
}

/// Device and inode of an IPC socket file, so cleanup removes only the socket
/// one player created and never one a later player bound at the same path.
struct IPCSocketIdentity: Equatable, Sendable {
    static let captureWindow: TimeInterval = 5
    let device: Int64
    let inode: UInt64

    /// The socket at `path` now, or nil if nothing (or not a socket) is there.
    static func current(at path: String) -> IPCSocketIdentity? {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFSOCK else { return nil }
        return IPCSocketIdentity(device: Int64(info.st_dev), inode: UInt64(info.st_ino))
    }

    /// Unlinks `path` only while it is still this exact socket.
    @discardableResult
    func removeIfCurrent(at path: String) -> Bool {
        guard Self.current(at: path) == self else { return false }
        return unlink(path) == 0
    }
}
