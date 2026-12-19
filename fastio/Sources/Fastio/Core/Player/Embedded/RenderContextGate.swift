import Foundation

/// Serializes creation on a preparation worker or the first layer draw,
/// drawing, and teardown on the player queue. Configure the closures before
/// attaching the layer. Readiness snapshots never take the render lock.
final class RenderContextGate<GLContext>: @unchecked Sendable {
    /// Creates the context. Called on a worker with its CGL context
    /// current. Returns nil when creation failed.
    typealias Create = (GLContext) -> OpaquePointer?
    /// Tears the context down. Called with the CGL context that created it.
    typealias Free = (OpaquePointer, GLContext?) -> Void
    /// Draws one frame with the context current.
    typealias Render = (OpaquePointer, Int, Int) -> Void

    private let lock = NSLock()
    /// AppKit and the startup task may query readiness while a background
    /// thread is inside a driver call. Publish only the final state under a
    /// separate short lock, never held across a GL or mpv operation.
    private enum Availability { case detached, attached, ready }
    private let availabilityLock = NSLock()
    private var availability = Availability.detached
    private var attached = false
    private var stopped = false
    private var context: OpaquePointer?
    private var cgl: GLContext?
    /// Keeps the owner of `cgl` alive until after the context is freed.
    private var keepAlive: AnyObject?

    var create: Create = { _ in nil }
    var free: Free = { _, _ in }
    var render: Render = { _, _, _ in }

    init(create: @escaping Create = { _ in nil },
         free: @escaping Free = { _, _ in },
         render: @escaping Render = { _, _, _ in }) {
        self.create = create
        self.free = free
        self.render = render
    }

    /// `attach(layer:)` only records intent; it performs no GL work. The
    /// object that owns the CGL context is retained here so the context stays
    /// valid through `stop()`, where it must be current for the free.
    func attach(keepingAlive object: AnyObject? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        attached = true
        keepAlive = object
        availabilityLock.withLock { availability = context == nil ? .attached : .ready }
    }

    /// Whether a draw should be attempted. Does not create anything.
    var acceptsDraws: Bool {
        availabilityLock.withLock { availability != .detached }
    }

    /// Creates the context before any file loads, so mpv's video output has a
    /// renderer from the start. The caller makes `cgl` current first. Returns
    /// true when a context exists afterwards.
    @discardableResult
    func prepare(cgl preparingContext: GLContext) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard attached, !stopped else { return false }
        if context != nil { return true }
        guard let created = create(preparingContext) else { return false }
        context = created
        cgl = preparingContext
        availabilityLock.withLock { availability = .ready }
        return true
    }

    /// True once a render context exists and has not been freed.
    var isReady: Bool {
        availabilityLock.withLock { availability == .ready }
    }

    /// The first eligible draw creates the context; later draws reuse it.
    /// Creation and rendering are serialized with `stop()`, so a draw can
    /// never run against a context that was already freed.
    func draw(cgl drawingContext: GLContext, width: Int, height: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard attached, !stopped else { return }
        if context == nil {
            guard let created = create(drawingContext) else { return }
            context = created
            cgl = drawingContext
            availabilityLock.withLock { availability = .ready }
        }
        guard let context else { return }
        render(context, width, height)
    }

    /// Runs `body` with the existing context, serialized with `stop()` like a
    /// draw. Never creates a context. Returns false when nothing ran.
    @discardableResult
    func withContext(_ body: (OpaquePointer) -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard attached, !stopped, let context else { return false }
        body(context)
        return true
    }

    /// A deferred display attempt may outlive its drawable. Never create
    /// or use a renderer on a different current graphics context.
    @discardableResult
    func withContext(for current: GLContext, _ body: (OpaquePointer) -> Void) -> Bool where GLContext: Equatable {
        lock.lock()
        defer { lock.unlock() }
        guard attached, !stopped, let context, cgl == current else { return false }
        body(context)
        return true
    }

    /// Frees at most once and disables every later draw. Safe to call when no
    /// context was ever created.
    func stop() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true
        attached = false
        availabilityLock.withLock { availability = .detached }
        let contextToFree = context
        let cglToFree = cgl
        context = nil
        cgl = nil
        lock.unlock()
        // The lock is not held here: the free locks the CGL context, and a
        // draw may have entered draw() while holding it. No draw can start
        // now, so freeing outside the lock cannot race one.
        if let contextToFree {
            free(contextToFree, cglToFree)
        }
        // Only now may the layer (and with it the CGL context) go away.
        lock.lock()
        keepAlive = nil
        lock.unlock()
    }
}
