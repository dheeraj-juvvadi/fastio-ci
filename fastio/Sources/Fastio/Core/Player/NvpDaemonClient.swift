import Foundation
import Darwin
import CryptoKit

// MARK: - nvp daemon client (stage5 N)
//
// One long-lived `nvp daemon --control <sock>` owns the warm mpv, cache, link
// table and prefetch. The app talks newline-JSON over that socket. Every op is
// capability-gated by `{"op":"stats"}` returning `{"ok":true}`; callers fall
// back to the old per-session path when the daemon is not present. A crash is
// restarted at most three times in a rolling ten-minute window.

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
}

private final class NvpPending {
    let id: UUID
    let continuation: CheckedContinuation<NvpReply, Error>

    init(id: UUID, continuation: CheckedContinuation<NvpReply, Error>) {
        self.id = id
        self.continuation = continuation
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

    private let queue = DispatchQueue(label: "com.fastio.nvp-daemon.io", qos: .utility)
    private let readQueue = DispatchQueue(label: "com.fastio.nvp-daemon.read", qos: .utility)
    private var fd: Int32 = -1
    private var readerRunning = false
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
    /// Test-only: replace the `/usr/bin/nice nvp daemon` command line.
    static var spawnOverride: (@Sendable () -> Process)?

    private init() {}

    // MARK: Lifecycle

    /// Auto-started at launch; idempotent.
    func start() {
        guard !unsupported, process?.isRunning != true else { return }
        spawnDaemon()
    }

    func shutdown() {
        stopping = true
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
    }

    // MARK: Capability

    func isAvailable() async -> Bool {
        if let capability,
           Date().timeIntervalSince(capabilityCheckedAt) < Self.capabilityTTL {
            return capability
        }
        let available: Bool
        do {
            let reply = try await request(["op": "stats"])
            available = reply.ok
        } catch {
            available = false
        }
        capability = available
        capabilityCheckedAt = Date()
        return available
    }

    /// Cache keys never contain URLs. X5 has only a playback key, so it uses
    /// that; torrent paths build the daemon's `hash/file/size` form.
    nonisolated static func cacheKey(hash: String?, fileIdx: Int?, size: Int64?) -> String {
        let value = (hash ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.isEmpty { return "" }
        return "\(value)/\(fileIdx.map(String.init) ?? "-")/\(size.map(String.init) ?? "-")"
    }

    // MARK: Ops

    @discardableResult
    func open(key: String, url: String, start: Double, windowID: String?,
              sizeBytes: Int64? = nil, durationSeconds: Double? = nil) async -> Bool {
        let (reprobe, measurementTag) = await MainActor.run {
            let scope = PlaybackSourceAttempt.Scope.current
            return (RejectedPlaybackSources.shared.needsReprobe(cacheKey: key, scope: scope),
                    PlaybackSourceAttempt.measurementTag(url: url, scope: scope))
        }
        sourceIssue = nil
        openingKey = key
        var op: [String: Any] = [
            "op": "open",
            "key": key,
            "url": url,
            "start": start
        ]
        op["source_measurement"] = measurementTag
        if reprobe { op["recheck_placeholder"] = true }
        if let windowID { op["wid"] = windowID } else { op["wid"] = NSNull() }
        if let sizeBytes, sizeBytes > 0 { op["size_bytes"] = sizeBytes }
        if let durationSeconds, durationSeconds.isFinite, durationSeconds > 0 {
            op["duration_s"] = durationSeconds
        }
        let fingerprint = SHA256.hash(data: Data(url.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        NSLog("nvp open id=%@ start=%.3f size=%lld", fingerprint, start, sizeBytes ?? 0)
        let opened = await ok(op)
        if opened { activeKey = key; originFailures = 0 }
        return opened
    }

    func loadOSCIfNeeded(path: String, ipc: MpvIPC) {
        guard loadedScript != path else { return }
        ipc.command(["load-script", path])
        loadedScript = path
    }

    @discardableResult
    func prefetch(key: String, url: String, at: Double, bytes: Int) async -> Bool {
        let tag = await MainActor.run { PlaybackSourceAttempt.measurementTag(url: url, scope: .current) }
        return await ok([
            "op": "prefetch",
            "source_measurement": tag,
            "key": key,
            "url": url,
            "at": at,
            "bytes": bytes
        ])
    }

    /// Details-page warm-up: nvp walks the redirect once, pins the CDN host,
    /// reads the head and Cues, and parks a connection at `at` seconds, so
    /// the click needs no new walk or socket. A no-op for the playing title.
    @discardableResult
    func warm(key: String, url: String, at: Double,
              durationSeconds: Double?, sizeBytes: Int64?) async -> Bool {
        var payload: [String: Any] = ["op": "warm", "key": key, "url": url, "at": max(0, at)]
        if let durationSeconds, durationSeconds > 1 { payload["duration_s"] = durationSeconds }
        payload["source_measurement"] = await MainActor.run { PlaybackSourceAttempt.measurementTag(url: url, scope: .current) }
        if let sizeBytes, sizeBytes > 0 { payload["size_bytes"] = sizeBytes }
        return await ok(payload)
    }

    /// Quick-start upgrade: warm the picked source at `at` while another one
    /// plays. nvp runs it on the background budget (yields to the playing
    /// title), so it is allowed while playing, unlike `warm`.
    @discardableResult
    func warmUpgrade(key: String, url: String, at: Double, sizeBytes: Int64?) async -> Bool {
        var payload: [String: Any] = ["op": "warm", "key": key, "url": url,
                                      "at": max(0, at), "upgrade": true]
        payload["source_measurement"] = await MainActor.run { PlaybackSourceAttempt.measurementTag(url: url, scope: .current) }
        if let sizeBytes, sizeBytes > 0 { payload["size_bytes"] = sizeBytes }
        return await ok(payload)
    }

    /// Zero-wait next episode: nvp prepares the head and seek index on the
    /// background budget while another title plays, without parking a
    /// stream. Refused (false) when two of the four shared slots are not
    /// spare or both cache titles are taken.
    func warmNext(key: String, url: String, durationSeconds: Double?, sizeBytes: Int64?) async -> Bool {
        var payload: [String: Any] = ["op": "warm", "key": key, "url": url, "at": 0, "next": true]
        if let durationSeconds, durationSeconds > 1 { payload["duration_s"] = durationSeconds }
        payload["source_measurement"] = await MainActor.run { PlaybackSourceAttempt.measurementTag(url: url, scope: .current) }
        if let sizeBytes, sizeBytes > 0 { payload["size_bytes"] = sizeBytes }
        guard let reply = try? await request(payload), reply.ok else { return false }
        return reply.warmed ?? false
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
        await ok(["op": "forget", "key": key])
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
        await ok(["op": "embedded", "on": enabled])
    }

    /// URL of the prepared local proxy, once `open`/`prefetch` has one.
    func proxyURL() async -> URL? {
        guard let reply = try? await request(["op": "proxy"]), reply.ok,
              let value = reply.url else { return nil }
        return URL(string: value)
    }

    /// Telemetry from the app's libmpv event loop. Best effort; nvp uses it to
    /// log stall/position context. Never blocks playback when nvp is absent.
    func forwardMPVState(_ line: String, key: String) async {
        // A timed-out control connection must not suppress every subsequent
        // heartbeat. Reconnect to our running helper without launching a new one.
        guard !stopping, process?.isRunning == true, activeKey == key, openingKey == key else { return }
        _ = try? await request(["op": "mpv_state", "line": line, "key": key])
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
              let reply = try? await request(["op": "stats"], connectedOnly: true), reply.ok, reply.cacheKey == key,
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
        guard let reply = try? await request(["op": "stats"]), reply.ok else { return nil }
        return reply.cacheJSON
    }

    func playbackStats() async -> (cacheJSON: String?, health: NvpOriginHealth?) {
        guard let reply = try? await request(["op": "stats"]), reply.ok else { return (nil, nil) }
        return (reply.cacheJSON, reply.originHealth)
    }

    @discardableResult
    func stop() async -> Bool {
        await ok(["op": "stop"])
    }

    @discardableResult
    func quit() async -> Bool {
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

    private func request(_ op: [String: Any], connectedOnly: Bool = false) async throws -> NvpReply {
        if connectedOnly {
            guard fd >= 0 else { throw NvpDaemonError.unavailable }
        } else {
            guard await ensureConnected() else { throw NvpDaemonError.unavailable }
        }
        let payload = try JSONSerialization.data(withJSONObject: op)
        var line = payload
        line.append(0x0A)
        let id = UUID()
        let target = fd
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<NvpReply, Error>) in
            pending.append(NvpPending(id: id, continuation: continuation))
            let queue = self.queue
            queue.async { [weak self] in
                guard let self else { return }
                guard Self.writeAll(fd: target, data: line) else {
                    Task { await self.connectionLost(fd: target) }
                    return
                }
            }
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.requestTimeout * 1_000_000_000))
                await self?.timeout(id: id)
            }
        }
    }

    private func timeout(id: UUID) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        let item = pending.remove(at: index)
        item.continuation.resume(throwing: NvpDaemonError.timeout)
        // Replies carry no request id; after a timeout the stream's ordering is
        // unknown, so drop the connection instead of mis-delivering the reply.
        connectionLost(fd: fd)
    }

    private func finish(_ reply: NvpReply) {
        guard !pending.isEmpty else { return }
        let item = pending.removeFirst()
        item.continuation.resume(returning: reply)
    }

    private func failPending() {
        let items = pending
        pending.removeAll()
        for item in items {
            item.continuation.resume(throwing: NvpDaemonError.disconnected)
        }
    }

    private func ensureConnected() async -> Bool {
        if fd >= 0 { return true }
        if !unsupported, process?.isRunning != true, Date() >= restartBlockedUntil {
            spawnDaemon()
        }
        guard process?.isRunning == true else { return false }
        var deadline = Date().addingTimeInterval(Self.requestTimeout)
        while Date() < deadline {
            if let connected = await connect() {
                fd = connected
                connectedOnce = true
                connectFailures = 0
                startReader(fd: connected)
                return true
            }
            connectFailures += 1
            // Three misses against a child that has had time to bind means the
            // socket was unlinked (or the daemon wedged): replace our own child.
            if connectFailures >= 3,
               process?.isRunning == true,
               Date().timeIntervalSince(processStartedAt) > 2 {
                guard await restartUnreachableDaemon() else { return false }
                deadline = Date().addingTimeInterval(Self.requestTimeout)
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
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
        guard !stopping else { return false }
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

    private func startReader(fd: Int32) {
        guard !readerRunning else { return }
        readerRunning = true
        let queue = readQueue
        queue.async { [weak self] in
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = chunk.withUnsafeMutableBytes { raw in
                    Darwin.read(fd, raw.baseAddress, raw.count)
                }
                if count <= 0 { break }
                buffer.append(contentsOf: chunk[0..<count])
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: buffer.startIndex..<newline)
                    buffer.removeSubrange(buffer.startIndex..<buffer.index(after: newline))
                    guard !lineData.isEmpty,
                          let line = String(data: lineData, encoding: .utf8) else { continue }
                    Task { await self?.handle(line: line) }
                }
            }
            Task { await self?.connectionLost(fd: fd) }
        }
    }

    private func handle(line: String) {
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }

        if let name = object["event"] as? String {
            let kind = NvpDaemonEvent.Kind(rawValue: name) ?? .other
            let event = NvpDaemonEvent(
                kind: kind,
                name: name,
                key: object["key"] as? String,
                at: Self.doubleValue(object["at"]),
                reason: object["reason"] as? String
            )
            if event.kind == .originDown, let key = event.key, key == openingKey,
               let issue = ProviderSourceIssue(reason: event.reason), sourceIssue?.issue != .placeholder {
                sourceIssue = (key, issue)
            }
            for consumer in eventConsumers.values {
                consumer.yield(event)
            }
            return
        }

        finish(NvpReply(
            ok: object["ok"] as? Bool ?? false,
            err: object["err"] as? String,
            cacheJSON: NvpCacheSnapshot.json(from: object["stats"] as? [String: Any] ?? object),
            originHealth: NvpOriginHealth(object["stats"] as? [String: Any] ?? object),
            url: object["url"] as? String,
            ready: object["ready"] as? Bool,
            durationSeconds: Self.doubleValue(object["duration_s"]),
            warmed: object["warmed"] as? Bool,
            cacheKey: object["key"] as? String,
            proxyPort: object["proxy_port"] as? Int,
            aheadSeconds: Self.doubleValue(object["ahead_s"])
        ))
    }

    private func connectionLost(fd: Int32) {
        guard self.fd == fd else { return }
        if fd >= 0 {
            Darwin.shutdown(fd, Int32(SHUT_RDWR))
            Darwin.close(fd)
        }
        self.fd = -1
        readerRunning = false
        failPending()
    }

    private func closeConnection() {
        connectionLost(fd: fd)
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
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nice")
        process.arguments = ["-n", "10", binary, "daemon", "--control", Self.socketPath]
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
            let digest = (try? Data(contentsOf: URL(fileURLWithPath: binary)))
                .map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() } ?? "unreadable"
            NSLog("nvp launch pid=%d path=%@ sha256=%@", process.processIdentifier, binary, digest)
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
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }
}
