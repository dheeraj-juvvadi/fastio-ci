import Foundation
import CoreFoundation
import Darwin
import CryptoKit
import Dispatch

// One long-lived daemon owns the two-title cache and shared transfer
// budget. Its control protocol is newline JSON with ordered replies and
// keyed preparation events. Background clients share a capability probe. Foreground sessions
// can verify their required player mode directly during startup.

struct NvpDaemonEvent: Sendable {
    enum Kind: String, Sendable {
        case firstFrame = "first_frame"
        case stall
        case linkExpiring = "link_expiring"
        case ended
        case originDown = "origin_down"
        case disconnected
        case other
    }

    let kind: Kind
    let name: String
    let key: String?
    let at: Double?
    let reason: String?
}

enum NvpDaemonError: Error, Sendable {
    case unavailable
    case timeout
    case disconnected
}

enum NvpProxyResult: Equatable, Sendable {
    case ready(URL)
    case failed(ProviderSourceIssue)
    case timedOut
    case unavailable
    case cancelled
}

/// One keyed stats reply. These counters are daemon-process totals, so a
/// renewer must baseline them before attributing a change to its active file.
struct NvpLinkSample: Sendable {
    let health: NvpOriginHealth
    let endedEarly: Int64?
    let status429: Int64?
    let cooldownWaitUS: Int64?

    init(_ fields: [String: Any]) {
        func counter(_ name: String) -> Int64? {
            guard let value = fields[name] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                  let count = value as? Int64, count >= 0 else { return nil }
            return count
        }
        health = NvpOriginHealth(fields)
        endedEarly = counter("ended_early")
        status429 = counter("status_429")
        cooldownWaitUS = counter("origin_cooldown_wait_us")
    }
}

private struct NvpCapabilities: Sendable {
    var seekCommit = false
    var preheatRange = false

    init(_ fields: [String: Any] = [:]) {
        // JSON true also bridges to NSNumber(1). Versions are integers.
        func versionOne(_ key: String) -> Bool {
            guard let number = fields[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  !["f", "d"].contains(String(cString: number.objCType)) else { return false }
            return number == 1
        }
        seekCommit = versionOne("seek_commit")
        preheatRange = versionOne("preheat_range")
    }
}

private struct NvpReply: Sendable {
    let ok: Bool
    let err: String?
    let cacheJSON: String?
    let originHealth: NvpOriginHealth?
    let url: String?
    var ready: Bool? = nil
    var durationSeconds: Double? = nil
    var warmed: Bool? = nil
    var cacheKey: String? = nil
    var proxyPort: Int? = nil
    var aheadSeconds: Double? = nil
    var playerSocket: String? = nil
    var rewindOnDisk: Bool? = nil
    var measuredBytes: Int64? = nil
    var ramOnlyAhead = false
    var owner: String? = nil
    var capabilities: NvpCapabilities? = nil
    var admitted = false
    var linkSample: NvpLinkSample? = nil
}

private final class NvpPending {
    let id: UUID
    let continuation: CheckedContinuation<NvpReply, Error>
    let stats: Stats
    let opening: UInt64?
    var timer: Task<Void, Never>?

    enum Stats { case none, preparation, health, snapshot, both, renewal }

    init(id: UUID, stats: Stats, opening: UInt64?, continuation: CheckedContinuation<NvpReply, Error>) {
        self.id = id
        self.stats = stats
        self.opening = opening
        self.continuation = continuation
    }
}

/// Keep the descriptor alive until the old reader and any queued writes have
/// drained. A reconnect must never deliver their bytes to a reused descriptor.
private final class NvpConnection: Sendable {
    let fd: Int32
    init(_ fd: Int32) { self.fd = fd }
    deinit { Darwin.close(fd) }
}

/// Diagnostic only. Serializing here lets restarts share a single digest
/// without holding the daemon actor during file I/O or hashing. A replacement
/// at the same path or an in-place update must invalidate the cached result.
private actor NvpExecutableDigest {
    static let shared = NvpExecutableDigest()

    private struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modified: time_t
        let modifiedNanos: Int
        let changed: time_t
        let changedNanos: Int

        init?(_ file: FileHandle) {
            var info = stat()
            guard fstat(file.fileDescriptor, &info) == 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modified = info.st_mtimespec.tv_sec
            modifiedNanos = info.st_mtimespec.tv_nsec
            changed = info.st_ctimespec.tv_sec
            changedNanos = info.st_ctimespec.tv_nsec
        }
    }

    private var cached: (identity: Identity, digest: String)?

    func digest(at path: String) -> String {
        guard let file = FileHandle(forReadingAtPath: path) else { return "unreadable" }
        defer { try? file.close() }
        guard let identity = Identity(file) else { return "unreadable" }
        if let cached, cached.identity == identity { return cached.digest }
        do {
            var hash = SHA256()
            while let chunk = try file.read(upToCount: 1 << 20), !chunk.isEmpty {
                hash.update(data: chunk)
            }
            guard Identity(file) == identity else { return "changed" }
            let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
            cached = (identity, digest)
            return digest
        } catch {
            return "unreadable"
        }
    }
}

/// Resumes exactly once, whichever comes first: process exit or timeout.
private final class NvpExitWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?

    func attach(_ continuation: CheckedContinuation<Bool, Never>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    func finish(exited: Bool) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: exited)
    }
}

actor NvpDaemonClient {
    static let shared = NvpDaemonClient()
    /// The production socket the app's warm daemon listens on.
    static let productionSocketPath = "/tmp/fio-\(getuid())-daemon.sock"
    /// Test-only: point the client at an isolated socket. Tests must set this
    /// so they never unlink the socket of a running app.
    nonisolated(unsafe) static var socketPathOverride: String?
    static var socketPath: String {
        if let override = socketPathOverride, !override.isEmpty { return override }
        if let env = ProcessInfo.processInfo.environment["FASTIO_DAEMON_SOCKET"], !env.isEmpty {
            return env
        }
        return productionSocketPath
    }
    static var mpvSocketPath: String { socketPath + ".mpv" }
    /// IPC server for the app-owned libmpv instance (not the warm daemon mpv).
    static var embeddedMpvSocketPath: String { socketPath + ".embedded.mpv" }

    private static let requestTimeout: TimeInterval = 2
    private static let restartWindow: TimeInterval = 10 * 60
    private static let restartLimit = 3
    private static let capabilityTTL: TimeInterval = 30
    private static let socketRestartWindow: TimeInterval = 60
    private static let socketRestartLimit = 2
    private static let socketRestartBlock: TimeInterval = 60

    private let queue = DispatchQueue(label: "com.fastio.nvp-daemon.io", qos: .userInitiated)
    private let readQueue = DispatchQueue(label: "com.fastio.nvp-daemon.read", qos: .userInitiated)
    private var connection: NvpConnection?
    private var featureProbe: Task<NvpCapabilities, Never>?
    private var fd: Int32 { connection?.fd ?? -1 }
    private var connecting: (id: UUID, task: Task<Bool, Never>)?
    private var probing: (id: UUID, task: Task<Bool, Never>)?
    private var pending: [NvpPending] = []
    private var eventConsumers: [UUID: AsyncStream<NvpDaemonEvent>.Continuation] = [:]

    private var process: Process?
    private var restarts: [Date] = []
    private var stopping = false
    private var unsupported = false
    private var connectedOnce = false
    private var capability: Bool?
    private var capabilityCheckedAt = Date.distantPast
    private var logPipe: Pipe?
    private var logBuffer = Data()
    private var sourceIssue: (key: String, issue: ProviderSourceIssue)?
    private var openingKey: String?
    private var openEpoch: UInt64 = 0
    // Accessed only by the daemon actor. The open acknowledgement and an
    // event may share a read, before the session gets a chance to subscribe.
    private final class ProxyPreparation {
        let epoch: UInt64
        let key: String
        let owner: UUID
        var acknowledged = false
        var generation: UInt64?
        var submitted = false
        var lastSeekSerial: UInt64 = 0
        var packetReserve: (seconds: Double, at: TimeInterval)?
        var result: NvpProxyResult?
        var failureHealth: NvpOriginHealth?
        var waiters: [UUID: (CheckedContinuation<NvpProxyResult, Never>, Task<Void, Never>)] = [:]
        var probe: Task<Void, Never>?
        var retryMS = 8
        var pendingProbes = 0

        init(epoch: UInt64, key: String, owner: UUID) {
            self.epoch = epoch
            self.key = key
            self.owner = owner
        }

        func finish(_ result: NvpProxyResult) {
            self.result = result
            probe?.cancel()
            probe = nil
            for (waiter, timer) in waiters.values {
                timer.cancel()
                waiter.resume(returning: result)
            }
            waiters.removeAll()
        }
    }

    private var preparation: ProxyPreparation?

    private func retireOpen() {
        openEpoch &+= 1
        preparation?.finish(.cancelled)
        preparation = nil
        activeKey = nil
        openingKey = nil
        sourceIssue = nil
    }

    // At most the two entries nvp can hold. A stale cancellation may only
    // drop the exact speculative request it owns, never a later open or warm.
    private final class WarmRecord {
        var owner: UUID
        let tag: String
        var kind: PlaybackWarmTarget.Kind
        let at: Double
        var issued = ContinuousClock.now
        var failed = false
        var result: Bool?
        var waiters: [CheckedContinuation<Bool, Never>] = []

        init(owner: UUID, tag: String, kind: PlaybackWarmTarget.Kind, at: Double) {
            self.owner = owner
            self.tag = tag
            self.kind = kind
            self.at = at
        }

        func finish(_ admitted: Bool) {
            result = admitted
            for waiter in waiters { waiter.resume(returning: admitted) }
            waiters.removeAll()
        }
    }
    private var warms: [String: WarmRecord] = [:]
    func knownSourceIssue(for key: String) -> ProviderSourceIssue? {
        sourceIssue?.key == key ? sourceIssue?.issue : nil
    }

    private var originFailures = 0
    private var loadedScript: String?
    private var activeKey: String?
    private var connectFailures = 0
    private var processStartedAt = Date.distantPast
    private var socketRestarts: [Date] = []
    private var restartBlockedUntil = Date.distantPast
    private var socketRestartInFlight = false
    /// Test-only: replace the `nvp daemon` command line.
    nonisolated(unsafe) static var spawnOverride: (@Sendable () -> Process)?

    private init() {}

    /// Offline protocol fixtures own one end of a private socket pair. No
    /// process is launched and the app's production socket is never touched.
    static func connectedForTests(_ descriptor: Int32) async -> NvpDaemonClient {
        let client = NvpDaemonClient()
        await client.installConnection(descriptor, fixture: true)
        return client
    }

    // MARK: Lifecycle

    /// Auto-started at launch; idempotent.
    func start() {
        guard !unsupported, !socketRestartInFlight, Date() >= restartBlockedUntil,
              process?.isRunning != true else { return }
        stopping = false
        spawnDaemon()
    }

    /// Connect without changing the current player mode or issuing a stats
    /// request. Concurrent prewarms and opens share one connection attempt.
    func prepareForPlayback() async {
        guard !Task.isCancelled, !stopping else { return }
        _ = await ensureConnected()
    }

    private func cancelStartup() {
        connecting?.task.cancel()
        connecting = nil
        probing?.task.cancel()
        probing = nil
        capability = nil
        capabilityCheckedAt = .distantPast
        retireOpen()
        warms.removeAll()
    }

    func shutdown() {
        stopping = true
        cancelStartup()
        connectFailures = 0
        closeConnection()
        process?.terminate()
        process = nil
    }

    func testProcessPID() -> pid_t? { process?.processIdentifier }

    /// Test hooks: drive the private connect path without a real request.
    func ensureConnectedForTests() async -> Bool { await ensureConnected() }
    func dropConnectionForTests() { closeConnection() }
    func unreachableRestartCountForTests() -> Int { socketRestarts.count }

    func resetForTests() {
        cancelStartup()
        closeConnection()
        process?.terminate()
        process = nil
        stopping = false
        unsupported = false
        restarts.removeAll()
        connectFailures = 0
        processStartedAt = .distantPast
        socketRestarts.removeAll()
        restartBlockedUntil = .distantPast
        socketRestartInFlight = false
        capability = nil
        capabilityCheckedAt = .distantPast
        connectedOnce = false
        activeKey = nil
        openingKey = nil
        sourceIssue = nil
    }

    // MARK: Capability

    func isAvailable() async -> Bool {
        guard !Task.isCancelled, !stopping else { return false }
        if let capability,
           Date().timeIntervalSince(capabilityCheckedAt) < Self.capabilityTTL {
            return capability
        }
        if let probing { return await probing.task.value }
        let id = UUID()
        let task = Task {
            let available = await stats()
            guard !Task.isCancelled, probing?.id == id else { return false }
            probing = nil
            capability = available
            capabilityCheckedAt = Date()
            return available
        }
        probing = (id, task)
        return await task.value
    }

    /// Optional commands share a single lazy probe per control connection.
    /// A legacy reply is authoritative until this socket is replaced.
    private func features(on socket: NvpConnection) async -> NvpCapabilities {
        if let featureProbe { return await featureProbe.value }
        let probe = Task { () -> NvpCapabilities in
            guard connection === socket, !stopping,
                  let reply = try? await request(["op": "capabilities"], connectedOnly: true),
                  reply.ok, connection === socket, let capabilities = reply.capabilities else {
                return NvpCapabilities()
            }
            return capabilities
        }
        featureProbe = probe
        return await probe.value
    }

    /// Every speculative path must send the same hash/file/size key as
    /// open. A history ID alone is not a valid daemon cache key.
    nonisolated static func cacheKey(hash: String?, fileIdx: Int?, size: Int64?) -> String {
        let value = (hash ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.isEmpty { return "" }
        return "\(value)/\(fileIdx.map(String.init) ?? "-")/\(size.map(String.init) ?? "-")"
    }

    // MARK: Ops

    @discardableResult
    func open(key: String, url: String, start: Double, windowID: String?,
              sizeBytes: Int64? = nil, durationSeconds: Double? = nil, owner: UUID? = nil) async -> Bool {
        guard !Task.isCancelled, !stopping else { return false }
        retireOpen()
        let epoch = openEpoch
        openingKey = key
        if let owner { preparation = ProxyPreparation(epoch: epoch, key: key, owner: owner) }
        let (reprobe, scope) = await MainActor.run {
            let scope = PlaybackSourceAttempt.Scope.current
            return (RejectedPlaybackSources.shared.needsReprobe(cacheKey: key, scope: scope), scope)
        }
        guard !Task.isCancelled, epoch == openEpoch else { return false }
        if let failed = warms[key], failed.failed {
            // A failed prepare has no cache to adopt. Retire that entry or
            // the daemon will wait for an already finished preparation.
            await discardWarm(key: key, owner: failed.owner)
            guard !Task.isCancelled, epoch == openEpoch else { return false }
        }
        warms.removeAll(keepingCapacity: true)
        var op: [String: Any] = [
            "op": "open",
            "key": key,
            "url": url,
            "start": start
        ]
        op["source_measurement"] = PlaybackSourceAttempt.measurementTag(url: url, scope: scope)
        if let owner {
            op["owner"] = owner.uuidString
            // Opt in on open itself. Older helpers ignore both fields and
            // return a plain acknowledgement, which selects the fallback.
            op["prepare_wait"] = true
            op["request_id"] = epoch
        }
        if reprobe { op["recheck_placeholder"] = true }
        if let windowID { op["wid"] = windowID } else { op["wid"] = NSNull() }
        if let sizeBytes, sizeBytes > 0 { op["size_bytes"] = sizeBytes }
        if let durationSeconds, durationSeconds.isFinite, durationSeconds > 0 {
            op["duration_s"] = durationSeconds
        }
        let reply = try? await request(op, stats: .preparation, opening: epoch)
        guard epoch == openEpoch else { return false }
        if let owner, Task.isCancelled {
            await releaseEmbedded(owner: owner)
            return false
        }
        guard reply?.ok == true else { return false }
        activeKey = key
        originFailures = 0
        return true
    }

    func loadOSCIfNeeded(path: String, ipc: MpvIPC) {
        guard loadedScript != path else { return }
        ipc.command(["load-script", path])
        loadedScript = path
    }

    @discardableResult
    func prefetch(key: String, url: String, at: Double, bytes: Int) async -> Bool {
        let scope = await PlaybackSourceAttempt.Scope.current
        return await prepareWarm(.init(kind: .resume(bytes: bytes), scope: scope, key: key, url: url, at: at),
                                 owner: UUID())
    }

    /// Details-page warm-up: nvp walks the redirect once, pins the CDN host,
    /// reads the head and Cues, and parks a connection at `at` seconds, so
    /// the click needs no new walk or socket. A no-op for the playing title.
    @discardableResult
    func warm(key: String, url: String, at: Double,
              durationSeconds: Double?, sizeBytes: Int64?) async -> Bool {
        let scope = await PlaybackSourceAttempt.Scope.current
        return await prepareWarm(.init(kind: .details, scope: scope, key: key, url: url, at: at,
                                       durationSeconds: durationSeconds, sizeBytes: sizeBytes), owner: UUID())
    }

    /// Quick-start upgrade: warm the picked source at `at` while another one
    /// plays. nvp runs it on the background budget (yields to the playing
    /// title), so it is allowed while playing, unlike `warm`.
    @discardableResult
    func warmUpgrade(key: String, url: String, at: Double, sizeBytes: Int64?) async -> Bool {
        var payload: [String: Any] = ["op": "warm", "key": key, "url": url,
                                      "at": max(0, at), "upgrade": true]
        let scope = await PlaybackSourceAttempt.Scope.current
        guard !Task.isCancelled else { return false }
        warms[key] = nil
        payload["source_measurement"] = PlaybackSourceAttempt.measurementTag(url: url, scope: scope)
        if let sizeBytes, sizeBytes > 0 { payload["size_bytes"] = sizeBytes }
        guard let reply = try? await request(payload) else { return false }
        return reply.ok && reply.warmed != false
    }

    /// Zero-wait next episode: nvp prepares the head and seek index on the
    /// background budget while another title plays, without parking a
    /// stream. Refused (false) when two of the four shared slots are not
    /// spare or both cache titles are taken.
    func warmNext(key: String, url: String, durationSeconds: Double?, sizeBytes: Int64?) async -> Bool {
        let scope = await PlaybackSourceAttempt.Scope.current
        return await prepareWarm(.init(kind: .next, scope: scope, key: key, url: url,
                                       durationSeconds: durationSeconds, sizeBytes: sizeBytes), owner: UUID())
    }

    func prepareWarm(_ target: PlaybackWarmTarget, owner: UUID) async -> Bool {
        let epoch = openEpoch
        guard !Task.isCancelled, target.at.isFinite, target.at >= 0, !target.key.isEmpty,
              await ensureConnected(), !Task.isCancelled, openEpoch == epoch else { return false }
        let key = target.key
        if let prior = warms[key], prior.failed {
            await discardWarm(key: key, owner: prior.owner)
            guard !Task.isCancelled, openEpoch == epoch, connection != nil else { return false }
        }
        let tag = PlaybackSourceAttempt.measurementTag(url: target.url, scope: target.scope)
        let record = WarmRecord(owner: owner, tag: tag, kind: target.kind, at: target.at)
        if let prior = warms[key], !prior.failed, prior.tag == tag, prior.at == target.at,
           target.kind == .opening || prior.kind == target.kind {
            // Transfer ownership even when the previous command is still on
            // the wire. The daemon will reuse its in-progress preparation.
            prior.owner = owner
            prior.kind = target.kind
            prior.issued = .now
            if let result = prior.result { return result }
            return await withCheckedContinuation { prior.waiters.append($0) }
        }
        var op: [String: Any] = ["op": "warm", "key": key, "url": target.url,
                                 "at": max(0, target.at), "source_measurement": tag]
        if let duration = target.durationSeconds, duration.isFinite, duration > 1 { op["duration_s"] = duration }
        if let size = target.sizeBytes, size > 0 { op["size_bytes"] = size }
        switch target.kind {
        case .resume(let bytes):
            op["op"] = "prefetch"
            op["bytes"] = bytes
        case .details: break
        case .next, .opening:
            // nvp admits head/index preparation only with room in the shared
            // four-slot pool. No extra parked connection, including on click.
            op["next"] = true
        }
        if op["next"] == nil {
            // A plain legacy acknowledgement cannot distinguish a skipped
            // Details warm. Request the admission snapshot on this same op.
            // Zero is reserved for warm notifications, never an open epoch.
            op["prepare_wait"] = true
            op["request_id"] = 0
        }
        warms[key] = record
        if warms.count > 2, let oldest = warms.min(by: { $0.value.issued < $1.value.issued }) {
            warms[oldest.key] = nil
        }
        let reply = try? await request(op, stats: .preparation)
        let admitted = reply?.ok == true && (reply?.warmed ?? (op["next"] == nil))
            && reply?.originHealth?.down != true && !record.failed
        record.finish(admitted)
        if !admitted, !record.failed, warms[key] === record { warms[key] = nil }
        return admitted
    }

    /// A navigation cancellation is passive. Never start or reconnect to
    /// the helper just to discard a warm from an older connection.
    func discardWarm(key: String, owner: UUID) async {
        guard warms[key]?.owner == owner else { return }
        warms[key] = nil
        _ = try? await request(["op": "forget", "key": key], connectedOnly: true)
    }

    /// SeasonPackAdvance also uses the public warmNext operation. Its
    /// teardown may arrive after another session has adopted the same key.
    func discardNext(key: String, issuedBefore cutoff: ContinuousClock.Instant) async {
        guard let record = warms[key], record.kind == .next, record.issued <= cutoff else { return }
        await discardWarm(key: key, owner: record.owner)
    }

    /// Whether the warmed source holds the cluster mpv would start from at
    /// `at`, plus the file's own duration (0 while unknown).
    func warmStatus(key: String, at: Double) async -> (ready: Bool, duration: Double)? {
        guard let reply = try? await request(["op": "warm_status", "key": key, "at": max(0, at)]),
              reply.ok else { return nil }
        return (reply.ready ?? false, reply.durationSeconds ?? 0)
    }

    /// Drop a non-active cache (the quick-start source after the switch).
    @discardableResult
    func forget(key: String) async -> Bool {
        warms[key] = nil
        return await ok(["op": "forget", "key": key])
    }

    func preparePreview(key: String, port: Int, token: UUID, url: String, bytes: Int64, duration: Double) async -> Bool {
        guard activeKey == key, openingKey == key, !stopping else { return false }
        return await ok(["op": "preview_lite", "key": key, "port": port, "token": token.uuidString,
                         "url": url, "size_bytes": bytes, "duration_s": duration])
    }

    @discardableResult
    func updatePreviewURL(key: String, port: Int, url: String) async -> Bool {
        guard activeKey == key, openingKey == key, !stopping else { return false }
        return await ok(["op": "preview_url", "key": key, "port": port, "url": url])
    }

    @discardableResult
    func swapURL(key: String, url: String) async -> Bool {
        let swapped = await ok(["op": "swap_url", "key": key, "url": url])
        if swapped { originFailures = 0 }
        return swapped
    }

    /// Proactive renewal of the same file's link: nvp keeps the bodies already
    /// streaming on the old (still valid) link and sends new requests to the
    /// fresh one. A daemon without the op answers "unknown operation"; then the
    /// full swap is the safe fallback.
    @discardableResult
    func renewURL(key: String, url: String) async -> Bool {
        guard let reply = try? await request(["op": "renew_url", "key": key, "url": url]) else { return false }
        if reply.ok { originFailures = 0; return true }
        if reply.err == "unknown operation" { return await swapURL(key: key, url: url) }
        return false
    }

    @discardableResult
    func grid(key: String, times: [Double]) async -> Bool {
        await ok(["op": "grid", "key": key, "times": times])
    }

    /// Best effort only. Never spawn or reconnect a helper for speculative
    /// reads, and never retry a declined range as an ordinary playback seek.
    @discardableResult
    func preheatRange(key: String, atSeconds: Double, durationSeconds: Double = 2.5) async -> Bool {
        guard !Task.isCancelled, !stopping, let socket = connection,
              !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              atSeconds.isFinite, atSeconds >= 0, durationSeconds.isFinite, durationSeconds > 0,
              openingKey == nil || activeKey == key else { return false }
        let epoch = openEpoch
        guard await features(on: socket).preheatRange, connection === socket, epoch == openEpoch,
              !stopping, !Task.isCancelled else { return false }
        let requestBody: [String: Any] = ["op": "preheat_range", "key": key, "at_s": atSeconds,
                                          "duration_s": durationSeconds]
        guard let reply = try? await request(requestBody, connectedOnly: true),
              connection === socket, epoch == openEpoch, !Task.isCancelled else { return false }
        return reply.ok && reply.admitted
    }

    /// The embedded owner survives a quick-start upgrade, but its cache key
    /// changes. A standalone play must still match the exact original key.
    func preheatReserve(key: String, owner: UUID?) async -> (key: String, seconds: Double)? {
        guard !Task.isCancelled, !stopping, let socket = connection, let activeKey,
              openingKey == activeKey, !activeKey.isEmpty else { return nil }
        if let owner {
            guard preparation?.owner == owner, preparation?.submitted == true else { return nil }
        } else {
            guard preparation == nil, activeKey == key else { return nil }
        }
        let epoch = openEpoch
        guard await features(on: socket).preheatRange, epoch == openEpoch, connection === socket,
              !Task.isCancelled else { return nil }
        // Most remuxes already report nvp's separate contiguous reserve in
        // the packet-budget heartbeat. Age it conservatively between reports.
        if let reserve = preparation?.packetReserve {
            let age = ProcessInfo.processInfo.systemUptime - reserve.at
            if (0...2).contains(age) { return (activeKey, max(0, reserve.seconds - age)) }
        }
        guard let reply = await passiveStats(key: activeKey), connection === socket, epoch == openEpoch,
              let health = reply.originHealth, !health.down, (health.throttleSeconds ?? 0) == 0,
              (health.budgetWaitSeconds ?? 0) == 0, let ahead = health.aheadSeconds else { return nil }
        return (activeKey, ahead)
    }

    @discardableResult
    func stats() async -> Bool {
        await ok(["op": "stats"])
    }

    func sharesTransferSlots(_ directory: URL) async -> Bool {
        await ok(["op": "transfer_slots", "directory": directory.path])
    }

    /// Embedded mode: nvp keeps cache/budget but leaves playback to the app's
    /// own libmpv instance.
    @discardableResult
    func setEmbedded(_ enabled: Bool) async -> Bool {
        if !enabled, preparation != nil { retireOpen() }
        return await ok(["op": "embedded", "on": enabled])
    }

    /// Request the external player before attaching IPC. New helpers use
    /// a generation-specific path. Legacy helpers already run a warm mpv.
    func standalonePlayerSocket() async -> String? {
        if preparation != nil { retireOpen() }
        guard let reply = try? await request(["op": "embedded", "on": false]), reply.ok else { return nil }
        return reply.playerSocket ?? Self.mpvSocketPath
    }

    /// Recheck after the renderer, resume alignment or any other suspension.
    /// A replacement session may own the very same cache key.
    func embeddedProxyStatus(key: String, owner: UUID) -> NvpProxyResult? {
        guard !Task.isCancelled, !stopping, let preparation, preparation.owner == owner,
              preparation.key == key, preparation.epoch == openEpoch else { return .cancelled }
        return preparation.result
    }

    /// Once the file is handed to mpv, outages belong to playback recovery.
    /// A later transient error must not permanently invalidate a live proxy.
    func confirmEmbeddedProxy(key: String, owner: UUID) -> NvpProxyResult {
        guard let status = embeddedProxyStatus(key: key, owner: owner) else { return .unavailable }
        if case .ready = status { preparation?.submitted = true }
        return status
    }

    /// Only a seek on the submitted proxy may retire old origin demand.
    /// Negotiate lazily so older helpers and initial playback pay no extra round trip.
    @discardableResult
    func commitSeek(key: String, owner: UUID, port: Int, serial: UInt64, targetSeconds: Double? = nil) async -> Bool {
        guard !Task.isCancelled, !stopping, let socket = connection, activeKey == key,
              let current = preparation, current.submitted, current.key == key, current.owner == owner,
              case .ready(let url)? = current.result, url.port == port, let generation = current.generation,
              serial > current.lastSeekSerial else { return false }
        current.lastSeekSerial = serial
        current.packetReserve = nil
        guard await features(on: socket).seekCommit, connection === socket, !Task.isCancelled, !stopping,
              preparation === current, current.lastSeekSerial == serial else { return false }
        var payload: [String: Any] = ["op": "seek_commit", "key": key, "owner": owner.uuidString,
                                      "generation": generation, "proxy_port": port, "seek_serial": serial]
        if let targetSeconds, targetSeconds.isFinite, targetSeconds >= 0 { payload["target_s"] = targetSeconds }
        let reply = try? await request(payload, connectedOnly: true)
        return reply?.ok == true && preparation === current && current.lastSeekSerial == serial
    }

    /// A preparing reply promises an event. Only an older helper needs a
    /// short, capped backoff. Failure can resolve even during a socket read.
    func waitForProxy(key: String, owner: UUID, timeout: Duration = .seconds(15)) async -> NvpProxyResult {
        if let status = embeddedProxyStatus(key: key, owner: owner) { return status }
        guard let preparation, preparation.acknowledged, activeKey == key else { return .unavailable }
        guard timeout > .zero else { return .timedOut }
        let id = UUID()
        let epoch = preparation.epoch
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { (waiter: CheckedContinuation<NvpProxyResult, Never>) in
                guard !Task.isCancelled, let current = self.preparation, current.epoch == epoch else {
                    waiter.resume(returning: .cancelled)
                    return
                }
                if let status = current.result {
                    waiter.resume(returning: status)
                    return
                }
                let timer = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    await self?.endProxyWait(id: id, epoch: epoch, result: .timedOut)
                }
                current.waiters[id] = (waiter, timer)
                if current.generation == nil, current.probe == nil { scheduleProxyProbe() }
            }
        } onCancel: {
            Task { await self.endProxyWait(id: id, epoch: epoch, result: .cancelled) }
        }
        guard epoch == openEpoch, !Task.isCancelled else { return .cancelled }
        return preparation.result ?? result
    }

    private func endProxyWait(id: UUID, epoch: UInt64, result: NvpProxyResult) {
        guard let preparation, preparation.epoch == epoch,
              let (waiter, timer) = preparation.waiters.removeValue(forKey: id) else { return }
        timer.cancel()
        if preparation.waiters.isEmpty {
            preparation.probe?.cancel()
            preparation.probe = nil
        }
        waiter.resume(returning: result)
    }

    private func scheduleProxyProbe(after delayMS: Int = 0) {
        guard let preparation, preparation.result == nil, !preparation.waiters.isEmpty else { return }
        let epoch = preparation.epoch
        preparation.probe?.cancel()
        preparation.probe = Task { [weak self] in
            if delayMS > 0 {
                do { try await Task.sleep(for: .milliseconds(delayMS)) } catch { return }
            }
            await self?.probeProxy(epoch: epoch)
        }
    }

    private func probeProxy(epoch: UInt64) async {
        guard !Task.isCancelled, let preparation, preparation.epoch == epoch else { return }
        let reply = try? await request(["op": "proxy", "key": preparation.key,
                                        "owner": preparation.owner.uuidString],
                                       connectedOnly: true, stats: .preparation)
        guard !Task.isCancelled, epoch == openEpoch, preparation.result == nil else { return }
        guard let reply else { preparation.finish(.unavailable); return }
        guard reply.cacheKey == nil || reply.cacheKey == preparation.key,
              reply.owner == nil || reply.owner == preparation.owner.uuidString else {
            preparation.finish(.cancelled)
            return
        }
        if let health = reply.originHealth, health.down {
            failPreparation(health)
        } else if !reply.ok && reply.err != "cache not ready" && reply.err != "preparing" {
            preparation.finish(.unavailable)
        } else if reply.ok, let url = reply.url {
            preparation.finish(Self.localProxy(url).map(NvpProxyResult.ready) ?? .unavailable)
        } else {
            // Some legacy helpers expose a failed warm only in keyed stats.
            // Keep stats off the warm-hit path and sample sparsely thereafter.
            preparation.pendingProbes += 1
            if preparation.pendingProbes % 4 == 3 {
                let stats = try? await request(["op": "stats"], connectedOnly: true, stats: .health)
                guard !Task.isCancelled, epoch == openEpoch, preparation.result == nil else { return }
                if let health = stats?.originHealth, health.key == preparation.key, health.down,
                   stats?.owner == nil || stats?.owner == preparation.owner.uuidString {
                    failPreparation(health)
                    return
                }
            }
            preparation.probe = nil
            scheduleProxyProbe(after: preparation.retryMS)
            preparation.retryMS = min(64, preparation.retryMS * 2)
        }
    }

    private static func localProxy(_ raw: String) -> URL? {
        guard let url = URL(string: raw), url.scheme == "http", url.host == "127.0.0.1",
              let port = url.port, (1...65535).contains(port), url.user == nil, url.password == nil else { return nil }
        return url
    }

    private func failPreparation(_ health: NvpOriginHealth) {
        guard let preparation, health.key == nil || health.key == preparation.key else { return }
        if preparation.submitted {
            if let issue = health.sourceIssue, sourceIssue?.issue != .placeholder {
                sourceIssue = (preparation.key, issue)
            }
            return
        }
        let issue = ProviderSourceIssue.explaining(current: health.sourceIssue,
            remembered: knownSourceIssue(for: preparation.key)) ?? .transport
        sourceIssue = (preparation.key, issue)
        preparation.failureHealth = health
        preparation.finish(.failed(issue))
    }

    /// The helper serializes subscription and completion. A notification
    /// must match both our open and the helper's particular cache creation.
    private func receivePreparation(_ object: [String: Any], reply: Bool) {
        guard let preparation, preparation.result == nil else { return }
        guard object["key"] as? String == preparation.key,
              object["request_id"] as? UInt64 == preparation.epoch,
              let generation = object["generation"] as? UInt64, generation > 0,
              reply || generation == preparation.generation else {
            if reply { preparation.finish(.cancelled) }
            return
        }
        switch object["state"] as? String {
        case "preparing" where reply:
            preparation.generation = generation
        case "ready":
            guard let raw = object["url"] as? String, let url = Self.localProxy(raw),
                  let port = object["proxy_port"] as? Int, url.port == port else {
                preparation.finish(.unavailable)
                return
            }
            preparation.generation = generation
            preparation.finish(.ready(url))
        case "failed":
            if object["reason"] as? String == "superseded" {
                preparation.finish(.cancelled)
            } else {
                failPreparation(NvpOriginHealth(object))
            }
        default:
            if reply { preparation.finish(.unavailable) }
        }
    }

    /// Compatibility for non-startup clients and quick-start handoffs.
    func proxyURL() async -> URL? {
        if let preparation, !preparation.submitted {
            let result = await waitForProxy(key: preparation.key, owner: preparation.owner,
                                            timeout: .milliseconds(200))
            if case .ready(let url) = result { return url }
            return nil
        }
        let epoch = openEpoch
        guard let reply = try? await request(["op": "proxy"]), reply.ok,
              !Task.isCancelled, epoch == openEpoch, let value = reply.url else { return nil }
        return Self.localProxy(value)
    }

    /// Telemetry from the app's libmpv event loop. Best effort; nvp uses it to
    /// log stall/position context. Never blocks playback when nvp is absent.
    @discardableResult
    func forwardMPVState(_ line: String, key: String, packetPort: Int? = nil,
                         owner session: UUID? = nil) async -> EmbeddedPacketBudget.Reserve? {
        // A timed-out control connection must not suppress every subsequent
        // heartbeat. Reconnect to our running helper without launching a new one.
        guard !stopping, let owner = process, owner.isRunning, activeKey == key, openingKey == key,
              session == nil || preparation?.owner == session else { return nil }
        let epoch = openEpoch
        let started = ProcessInfo.processInfo.systemUptime
        let seekSerial = preparation?.lastSeekSerial
        if packetPort == nil { preparation?.packetReserve = nil }
        var op: [String: Any] = ["op": "mpv_state", "line": line, "key": key,
                                 "packet_reserve": packetPort != nil]
        if let session { op["owner"] = session.uuidString }
        if let packetPort { op["proxy_port"] = packetPort }
        guard let reply = try? await request(op), epoch == openEpoch,
              reply.ok, let packetPort, reply.proxyPort == packetPort, reply.cacheKey == key,
              !stopping, process === owner, owner.isRunning, activeKey == key, openingKey == key,
              let ahead = reply.aheadSeconds, ahead.isFinite, ahead >= 0,
              let rewind = reply.rewindOnDisk else { return nil }
        if preparation?.lastSeekSerial == seekSerial { preparation?.packetReserve = (ahead, started) }
        return .init(ahead: ahead, rewindOnDisk: rewind, measuredBytes: reply.measuredBytes,
                     duration: reply.durationSeconds, ramOnlyAhead: reply.ramOnlyAhead)
    }

    /// A late close cannot clear the next stream, even for a reopen of
    /// the same file. No launch, reconnect or unscoped stop on teardown.
    func releaseEmbedded(owner: UUID) async {
        guard preparation?.owner == owner else { return }
        retireOpen()
        guard !stopping, fd >= 0 else { return }
        _ = try? await request(["op": "release_embedded", "owner": owner.uuidString], connectedOnly: true)
    }

    func previewReserve(key: String, port: Int) async -> Double? {
        guard activeKey == key, openingKey == key, !stopping,
              let reply = try? await request(["op": "stats"]), reply.ok, reply.proxyPort == port,
              activeKey == key, openingKey == key, !stopping,
              let seconds = reply.aheadSeconds, seconds.isFinite, seconds >= 0 else { return nil }
        return seconds
    }

    /// Read only an already connected daemon. A player switch during a stats
    /// request must discard the reply, even if both copies have the same name.
    private func passiveStats(key: String) async -> NvpReply? {
        let connection = fd
        guard !Task.isCancelled, !stopping, connection >= 0, let owner = process, owner.isRunning,
              !key.isEmpty, activeKey == key, openingKey == key,
              let reply = try? await request(["op": "stats"], connectedOnly: true, stats: .health), reply.ok, reply.cacheKey == key,
              !Task.isCancelled, !stopping, fd == connection, process === owner, owner.isRunning,
              activeKey == key, openingKey == key else { return nil }
        return reply
    }

    func passivePlaybackHealth(key: String) async -> NvpOriginHealth? {
        await passiveStats(key: key)?.originHealth
    }

    func seekAudioStatus(key: String) async -> (port: Int, ahead: Double)? {
        guard let reply = await passiveStats(key: key),
              let port = reply.proxyPort, (1...65535).contains(port),
              let ahead = reply.aheadSeconds, ahead.isFinite, ahead >= 0 else { return nil }
        return (port, ahead)
    }

    func cacheSnapshot() async -> String? {
        guard let reply = try? await request(["op": "stats"], stats: .snapshot), reply.ok else { return nil }
        return reply.cacheJSON
    }

    func startupHealth() async -> NvpOriginHealth? {
        if let failure = preparation?.failureHealth { return failure }
        guard let reply = try? await request(["op": "stats"], stats: .health), reply.ok else { return nil }
        return reply.originHealth
    }

    func playbackStats() async -> (cacheJSON: String?, health: NvpOriginHealth?) {
        guard let reply = try? await request(["op": "stats"], stats: .both), reply.ok else { return (nil, nil) }
        return (reply.cacheJSON, reply.originHealth)
    }

    /// Read the counters alongside health, without building an OSC snapshot
    /// or opening a second stats connection.
    func linkSample() async -> NvpLinkSample? {
        guard !Task.isCancelled, !stopping, let socket = connection else { return nil }
        let epoch = openEpoch
        guard let reply = try? await request(["op": "stats"], connectedOnly: true, stats: .renewal),
              reply.ok, connection === socket, epoch == openEpoch, !Task.isCancelled else { return nil }
        return reply.linkSample
    }

    @discardableResult
    func stop() async -> Bool {
        retireOpen()
        warms.removeAll()
        return await ok(["op": "stop"])
    }

    @discardableResult
    func quit() async -> Bool {
        retireOpen()
        let result = await ok(["op": "quit"])
        stopping = true
        return result
    }

    // MARK: Events

    func eventStream() -> AsyncStream<NvpDaemonEvent> {
        let (stream, continuation) = Self.makeEventStream()
        let id = UUID()
        eventConsumers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeEventConsumer(id) }
        }
        return stream
    }

    static let eventBufferLimit = 64

    /// A stalled UI consumer must not make the client buffer every daemon
    /// event for the rest of the session; the newest events are the useful
    /// ones (first frame, stall, link expiring).
    static func makeEventStream() -> (AsyncStream<NvpDaemonEvent>, AsyncStream<NvpDaemonEvent>.Continuation) {
        AsyncStream.makeStream(of: NvpDaemonEvent.self,
                               bufferingPolicy: .bufferingNewest(eventBufferLimit))
    }

    private func removeEventConsumer(_ id: UUID) {
        eventConsumers[id] = nil
    }

    // MARK: Helpers

    private func ok(_ op: [String: Any]) async -> Bool {
        do {
            return try await request(op).ok
        } catch {
            return false
        }
    }

    // MARK: Transport

    private func request(_ op: [String: Any], connectedOnly: Bool = false,
                         stats: NvpPending.Stats = .none, opening: UInt64? = nil) async throws -> NvpReply {
        if connectedOnly {
            guard fd >= 0 else { throw NvpDaemonError.unavailable }
        } else {
            try Task.checkCancellation()
            if connection == nil, !(await ensureConnected()) { throw NvpDaemonError.unavailable }
            try Task.checkCancellation()
        }
        if let opening, opening != openEpoch { throw CancellationError() }
        guard let target = connection else { throw NvpDaemonError.unavailable }
        var payload = try JSONSerialization.data(withJSONObject: op)
        payload.append(0x0A)
        let line = payload
        let id = UUID()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<NvpReply, Error>) in
            let item = NvpPending(id: id, stats: stats, opening: opening, continuation: continuation)
            pending.append(item)
            queue.async { [weak self] in
                guard let self else { return }
                guard Self.writeAll(fd: target.fd, data: line) else {
                    Task { await self.connectionLost(target) }
                    return
                }
            }
            item.timer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(Self.requestTimeout)) } catch { return }
                await self?.timeout(id: id)
            }
        }
    }

    private func timeout(id: UUID) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        let item = pending.remove(at: index)
        item.continuation.resume(throwing: NvpDaemonError.timeout)
        // Most replies carry no id. A timeout invalidates FIFO ordering.
        closeConnection()
    }

    private func finish(_ reply: NvpReply, object: [String: Any]) {
        guard !pending.isEmpty else { return }
        let item = pending.removeFirst()
        item.timer?.cancel()
        // Arm at the wire boundary, before resuming the async open. An
        // untagged failure ahead of this reply can belong to a prior warm.
        if let preparation, item.opening == preparation.epoch {
            preparation.acknowledged = reply.ok
            if reply.ok, object["state"] != nil {
                receivePreparation(object, reply: true)
            } else if let health = reply.originHealth, health.down {
                failPreparation(health)
            }
        }
        item.continuation.resume(returning: reply)
    }

    private func failPending() {
        let items = pending
        pending.removeAll()
        for item in items {
            item.timer?.cancel()
            item.continuation.resume(throwing: NvpDaemonError.disconnected)
        }
    }

    private func ensureConnected() async -> Bool {
        if fd >= 0 { return true }
        guard !stopping, !Task.isCancelled else { return false }
        if let connecting { return await connecting.task.value }
        let id = UUID()
        let task = Task {
            let connected = await establishConnection()
            guard connecting?.id == id else { return false }
            connecting = nil
            return connected
        }
        connecting = (id, task)
        return await task.value
    }

    private func establishConnection() async -> Bool {
        guard !Task.isCancelled, !stopping else { return false }
        if !unsupported, process?.isRunning != true, Date() >= restartBlockedUntil {
            spawnDaemon()
        }
        guard process?.isRunning == true else { return false }
        var deadline = Date().addingTimeInterval(Self.requestTimeout)
        var retryMS = 5
        while !Task.isCancelled, !stopping, Date() < deadline, let child = process, child.isRunning {
            if let connected = await connect() {
                guard !Task.isCancelled, !stopping, process === child, child.isRunning else {
                    Darwin.close(connected)
                    return false
                }
                installConnection(connected)
                return true
            }
            guard !Task.isCancelled, !stopping, process === child else { return false }
            connectFailures += 1
            // Three misses against a child that has had time to bind means the
            // socket was unlinked (or the daemon wedged): replace our own child.
            if connectFailures >= 3,
               process?.isRunning == true,
               Date().timeIntervalSince(processStartedAt) > 2 {
                guard await restartUnreachableDaemon() else { return false }
                deadline = Date().addingTimeInterval(Self.requestTimeout)
                retryMS = 5
            }
            do { try await Task.sleep(for: .milliseconds(retryMS)) } catch { return false }
            retryMS = min(40, retryMS * 2)
        }
        return false
    }

    /// Replaces a child whose socket vanished. The old child unlinks the socket
    /// while exiting, so it must be gone before a replacement binds; otherwise
    /// the new socket is deleted too and the cycle repeats.
    private func restartUnreachableDaemon() async -> Bool {
        connectFailures = 0
        guard !socketRestartInFlight else { return false }
        socketRestartInFlight = true
        defer { socketRestartInFlight = false }
        let now = Date()
        socketRestarts.removeAll { $0 < now.addingTimeInterval(-Self.socketRestartWindow) }
        guard socketRestarts.count < Self.socketRestartLimit else {
            restartBlockedUntil = now.addingTimeInterval(Self.socketRestartBlock)
            capability = false
            capabilityCheckedAt = now
            stopChildWithoutExitHandler()
            return false
        }
        guard !stopping, let old = process, old.isRunning else { return false }
        socketRestarts.append(now)
        old.terminationHandler = nil
        old.terminate()
        let exited = await waitForExit(old, timeout: 2)
        if !exited {
            _ = Darwin.kill(old.processIdentifier, SIGKILL)
            _ = await waitForExit(old, timeout: 2)
        }
        guard !Task.isCancelled, !stopping, process === old else { return false }
        if self.process === old { self.process = nil }
        logPipe?.fileHandleForReading.readabilityHandler = nil
        logPipe = nil
        processStartedAt = .distantPast
        spawnDaemon()
        return true
    }

    private func stopChildWithoutExitHandler() {
        if let process, process.isRunning {
            process.terminationHandler = nil
            process.terminate()
        }
        process = nil
        processStartedAt = .distantPast
        logPipe?.fileHandleForReading.readabilityHandler = nil
        logPipe = nil
        closeConnection()
    }

    /// Waits off-actor for `process` to exit, up to `timeout` seconds.
    private func waitForExit(_ process: Process, timeout: TimeInterval) async -> Bool {
        if !process.isRunning { return true }
        let waiter = NvpExitWaiter()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            waiter.attach(continuation)
            process.terminationHandler = { _ in waiter.finish(exited: true) }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                waiter.finish(exited: false)
            }
            if !process.isRunning { waiter.finish(exited: true) }
        }
    }

    private func connect() async -> Int32? {
        let path = Self.socketPath
        let queue = self.queue
        return await withCheckedContinuation { (continuation: CheckedContinuation<Int32?, Never>) in
            queue.async {
                continuation.resume(returning: Self.connectOnce(path: path))
            }
        }
    }

    private func installConnection(_ descriptor: Int32, fixture: Bool = false) {
        if fixture {
            // A closed test peer must never spawn a real daemon.
            unsupported = true
            var one: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        }
        let socket = NvpConnection(descriptor)
        connection = socket
        featureProbe = nil
        connectedOnce = true
        connectFailures = 0
        // One consumer preserves wire order even if
        // several replies and an event arrive in the same read. On overflow
        // close the socket instead of assigning a reply to the wrong op.
        let (lines, sink) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(256))
        Task {
            for await line in lines {
                guard connection === socket else { return }
                handle(data: line)
            }
            connectionLost(socket)
        }
        readQueue.async {
            defer { sink.finish() }
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = chunk.withUnsafeMutableBytes { raw in
                    Darwin.read(socket.fd, raw.baseAddress, raw.count)
                }
                if count < 0, errno == EINTR { continue }
                if count <= 0 { break }
                buffer.append(contentsOf: chunk[0..<count])
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: buffer.startIndex..<newline)
                    buffer.removeSubrange(buffer.startIndex..<buffer.index(after: newline))
                    guard !lineData.isEmpty else { continue }
                    guard case .enqueued = sink.yield(lineData) else { return }
                }
            }
        }
    }

    private func handle(data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { closeConnection(); return }

        if let name = object["event"] as? String {
            if name == "preparation" {
                receivePreparation(object, reply: false)
                return
            }
            let kind = NvpDaemonEvent.Kind(rawValue: name) ?? .other
            let event = NvpDaemonEvent(
                kind: kind,
                name: name,
                key: object["key"] as? String,
                at: Self.doubleValue(object["at"]),
                reason: object["reason"] as? String
            )
            if event.kind == .originDown, let key = event.key, let record = warms[key], key != activeKey,
               key != openingKey || preparation?.acknowledged != true {
                record.failed = true
                return
            }
            if let key = event.key, key == openingKey {
                if let preparation {
                    let owner = object["owner"] as? String
                    guard owner.map({ $0 == preparation.owner.uuidString }) ?? preparation.acknowledged else { return }
                    if event.kind == .originDown {
                        if let id = object["request_id"] as? UInt64, id != preparation.epoch { return }
                        if let generation = object["generation"] as? UInt64, generation != preparation.generation { return }
                        failPreparation(NvpOriginHealth(object))
                    }
                } else if event.kind == .originDown, let issue = ProviderSourceIssue(reason: event.reason),
                          sourceIssue?.issue != .placeholder {
                    sourceIssue = (key, issue)
                }
            }
            for consumer in eventConsumers.values {
                consumer.yield(event)
            }
            return
        }

        guard let stats = pending.first?.stats else { return }
        let fields = object["stats"] as? [String: Any] ?? object
        finish(NvpReply(
            ok: object["ok"] as? Bool ?? false,
            err: object["err"] as? String,
            cacheJSON: stats == .snapshot || stats == .both ? NvpCacheSnapshot.json(from: fields) : nil,
            originHealth: stats == .preparation ? NvpOriginHealth(fields, fallbackKey: preparation?.key)
                : stats == .health || stats == .both ? NvpOriginHealth(fields) : nil,
            url: object["url"] as? String,
            ready: object["ready"] as? Bool,
            durationSeconds: Self.doubleValue(object["duration_s"]),
            warmed: object["warmed"] as? Bool,
            cacheKey: object["key"] as? String,
            proxyPort: object["proxy_port"] as? Int,
            aheadSeconds: Self.doubleValue(object["ahead_s"]),
            playerSocket: object["mpv_socket"] as? String,
            rewindOnDisk: object["rewind_on_disk"] as? Bool,
            measuredBytes: object["measured_bytes"] as? Int64,
            ramOnlyAhead: object["ram_only_ahead"] as? Bool ?? false,
            owner: object["owner"] as? String,
            capabilities: (object["capabilities"] as? [String: Any]).map(NvpCapabilities.init),
            admitted: (object["admitted"] as? NSNumber).map {
                CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue
            } ?? false,
            linkSample: stats == .renewal ? NvpLinkSample(fields) : nil
        ), object: object)
    }

    private func connectionLost(_ socket: NvpConnection) {
        guard connection === socket else { return }
        connection = nil
        featureProbe?.cancel()
        featureProbe = nil
        Darwin.shutdown(socket.fd, Int32(SHUT_RDWR))
        capability = nil
        warms.removeAll()
        if let preparation, !preparation.submitted, preparation.failureHealth == nil,
           preparation.result != .cancelled {
            preparation.finish(.unavailable)
        }
        failPending()
    }

    private func closeConnection() {
        if let connection { connectionLost(connection) }
    }

    // MARK: Daemon process

    private func spawnDaemon() {
        guard !unsupported, process?.isRunning != true else { return }
        try? FileManager.default.removeItem(atPath: Self.socketPath)
        loadedScript = nil
        originFailures = 0

        if let spawnOverride = Self.spawnOverride {
            do {
                let process = spawnOverride()
                try process.run()
                self.process = process
                connectFailures = 0
                processStartedAt = Date()
                stopping = false
                capability = nil
                capabilityCheckedAt = .distantPast
            } catch {
                capability = false
                capabilityCheckedAt = Date()
            }
            return
        }
        guard let binary = PlayerBinaryLocator.resolveExecutable() else {
            capability = false
            capabilityCheckedAt = Date()
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["daemon", "--control", Self.socketPath]
        var environment = ProcessInfo.processInfo.environment
        let inheritedPath = environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + inheritedPath
        let slots = MediaConnectionSlot.sharedDirectory
        do {
            try MediaConnectionSlot.createDirectory(slots)
            environment["NVP_TRANSFER_SLOT_DIR"] = slots.path
        } catch {
            environment["NVP_TRANSFER_SLOT_DIR"] = nil
        }
        environment["NVP_PARENT_PID"] = String(ProcessInfo.processInfo.processIdentifier)
        environment["NVP_DEFER_MPV"] = "1"
        for name in ["NVP_HOT_MB", "NVP_COLD_MB", "NVP_AHEAD_MB", "NVP_AHEAD_SECS", "NVP_RATE_BPS"] {
            environment[name] = nil
        }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            Task { await self?.handleLog(data) }
        }
        process.terminationHandler = { [weak self] finished in
            let pid = finished.processIdentifier
            let status = finished.terminationStatus
            Task { await self?.daemonExited(pid: pid, status: status) }
        }
        do {
            try process.run()
            self.process = process
            // Hashing the entire executable is diagnostic work. The daemon
            // can already be binding the socket while this runs.
            let pid = process.processIdentifier
            Task.detached(priority: .background) {
                let digest = await NvpExecutableDigest.shared.digest(at: binary)
                NSLog("nvp launch pid=%d sha256=%@", pid, digest)
            }
            connectFailures = 0
            processStartedAt = Date()
            logPipe = pipe
            stopping = false
            capability = nil
            capabilityCheckedAt = .distantPast
        } catch {
            capability = false
            capabilityCheckedAt = Date()
        }
    }

    private func daemonExited(pid: Int32, status: Int32) {
        guard process?.processIdentifier == pid else { return }
        logPipe?.fileHandleForReading.readabilityHandler = nil
        logPipe = nil
        process = nil
        processStartedAt = .distantPast
        connectFailures = 0
        closeConnection()
        capability = nil
        capabilityCheckedAt = .distantPast
        guard !stopping, status != 0 else { return }
        let event = NvpDaemonEvent(kind: .disconnected, name: "disconnected", key: nil, at: nil, reason: nil)
        for consumer in eventConsumers.values { consumer.yield(event) }
        // An `nvp` without the daemon subcommand exits immediately; do not
        // thrash it on every capability probe.
        if !connectedOnce {
            unsupported = true
            capability = false
            capabilityCheckedAt = Date()
            return
        }
        scheduleRestart()
    }

    private func scheduleRestart() {
        let now = Date()
        restarts.removeAll { $0 < now.addingTimeInterval(-Self.restartWindow) }
        guard restarts.count < Self.restartLimit else {
            capability = false
            capabilityCheckedAt = now
            return
        }
        restarts.append(now)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard let self else { return }
            await self.restartIfNeeded()
        }
    }

    private func restartIfNeeded() {
        guard !stopping, process?.isRunning != true else { return }
        spawnDaemon()
    }

    private func handleLog(_ data: Data) {
        logBuffer.append(data)
        while let newline = logBuffer.firstIndex(of: 0x0A) {
            let line = String(decoding: logBuffer[..<newline], as: UTF8.self)
            logBuffer.removeSubrange(...newline)
            if let safe = DaemonDiagnostic.safeLine(line) {
                NSLog("nvp diagnostic pid=%d %@", process?.processIdentifier ?? 0, safe)
            }
            guard line.contains("nvp: origin "), let marker = line.range(of: "status="),
                  let status = Int(line[marker.upperBound...].prefix(while: { $0.isNumber })) else { continue }
            if status == 0 || (500...599).contains(status) { originFailures += 1 }
            else { originFailures = 0 }
            if originFailures == 3 {
                let event = NvpDaemonEvent(kind: .originDown, name: "origin_down", key: activeKey,
                                           at: nil, reason: "The streaming server is unavailable.")
                for consumer in eventConsumers.values { consumer.yield(event) }
            }
        }
        if logBuffer.count > 64 * 1024 { logBuffer.removeAll(keepingCapacity: true) }
    }

    // MARK: Socket plumbing

    private nonisolated static func writeAll(fd: Int32, data: Data) -> Bool {
        var offset = 0
        let ok = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while offset < data.count {
                let written = Darwin.write(fd, base + offset, data.count - offset)
                if written < 0, errno == EINTR { continue }
                if written <= 0 { return false }
                offset += written
            }
            return true
        }
        return ok
    }

    private nonisolated static func doubleValue(_ value: Any?) -> Double? {
        if let number = value as? Double { return number }
        if let number = value as? Int { return Double(number) }
        if let number = value as? NSNumber { return number.doubleValue }
        return nil
    }

    private nonisolated static func connectOnce(path: String) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let bytes = Array(path.utf8)
        guard bytes.count < capacity else {
            Darwin.close(fd)
            return nil
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            raw.copyBytes(from: bytes)
        }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            Darwin.close(fd)
            return nil
        }
        // A quiet daemon can sit on Home for minutes. Only an outstanding
        // request has a deadline. shutdown() interrupts the idle reader.
        var one: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            Darwin.close(fd)
            return nil
        }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }
}
