import CoreGraphics
import Foundation

/// A live playhead is positive evidence that the player is getting video,
/// even when the demuxer reports little or no readahead on a large source.
struct PreviewPlaybackClock {
    private var last: (time: Double, position: Double)?
    private var until = -Double.infinity

    mutating func observe(_ position: Double, now: Double = ProcessInfo.processInfo.systemUptime) {
        defer { last = (now, position) }
        guard let last else { return }
        let elapsed = now - last.time
        let delta = position - last.position
        if elapsed < 0 || elapsed > 0.75 || delta < 0 || delta > 1 {
            until = -.infinity
        } else if delta > 0 {
            until = now + 0.75
        }
    }

    func advancing(now: Double = ProcessInfo.processInfo.systemUptime) -> Bool { now < until }
}

struct ScenePreviewRequest: Hashable, Sendable {
    let id: Int
    let time: Double
    let width: Int
    let height: Int
    /// The standalone OSC uses four fields. In embedded mode the same message
    /// also carries the OSC's pixel rectangle, including its rendering raster.
    struct Placement: Hashable, Sendable {
        let x, y, canvasWidth, canvasHeight: Int
    }
    let placement: Placement?

    init?(_ payload: String?) {
        let fields = payload?.split(separator: "|", omittingEmptySubsequences: false) ?? []
        guard fields.count == 4 || fields.count == 8, let id = Int(fields[0]), id > 0,
              let time = Double(fields[1]), time.isFinite, (0...604800).contains(time),
              let width = Int(fields[2]), (16...320).contains(width),
              let height = Int(fields[3]), (9...180).contains(height) else { return nil }
        if fields.count == 8 {
            guard let x = Int(fields[4]), let y = Int(fields[5]),
                  let w = Int(fields[6]), let h = Int(fields[7]),
                  (width...65536).contains(w), (height...65536).contains(h),
                  (0...(w - width)).contains(x), (0...(h - height)).contains(y) else { return nil }
            placement = Placement(x: x, y: y, canvasWidth: w, canvasHeight: h)
        } else {
            placement = nil
        }
        self.id = id
        self.time = time
        self.width = width
        self.height = height
    }
}

/// A sweep samples at most once per 80 ms, with only one pending
/// destination. Never leave a stopped pointer behind a full backlog.
struct PreviewReadWindow: Sendable {
    static let spacing = 0.080
    private let capacity: Int
    private(set) var active: [Int] = []
    private var lastStart = -Double.infinity

    // Keep the original three-entry standalone window. The embedded
    // scheduler supplies its own stricter two-worker bound.
    init(capacity: Int = 3) { self.capacity = max(1, capacity) }

    func delay(at now: Double) -> Double {
        // At capacity, keep admitted reads alive while the pointer moves.
        // A new event replaces only the pending destination. Once movement
        // stops the last target can displace the oldest read after 100 ms.
        if active.count == capacity { return max(0.10, lastStart + 0.25 - now) }
        return max(0, lastStart + Self.spacing - now)
    }

    mutating func start(_ id: Int, at now: Double) -> Int? {
        let retired = active.count == capacity ? active.removeFirst() : nil
        active.append(id)
        lastStart = now
        return retired
    }

    mutating func finish(_ id: Int) { active.removeAll { $0 == id } }
}

/// Only temporary failures are eligible for a stationary retry. The helper
/// owns the shared origin leases and provider cooldown. Never bypass it by
/// requesting the original movie directly.
enum PreviewMiss: Error, Equatable, Sendable {
    case unavailable
    case busy
    // A slot or cue delay belongs to this target. Only provider cooldowns
    // should postpone a read after the user has moved to a different cue.
    case pending(Reason?, TimeInterval)
    case cooldown(TimeInterval)
    case renewed

    enum Reason: String, Sendable {
        case reserveLow = "reserve-low"
        case indexPending = "index-pending"
        case slotBusy = "slot-busy"
        case cooldown
        case seekActive = "seek-active"
        case filling
    }

    static func http(_ response: HTTPURLResponse) -> Self {
        switch response.statusCode {
        case 202:
            let reason = response.value(forHTTPHeaderField: "X-Fastio-Preview-Reason").flatMap(Reason.init(rawValue:))
            let ms = response.value(forHTTPHeaderField: "X-Fastio-Retry-Ms")
                .flatMap { UInt64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            let delay = ms.map { min(3600, Double($0) / 1000) } ?? RetryAfterParser.advertised(by: response)
            guard reason != nil || delay != nil else { return .busy }
            let retry = max(0.08, delay ?? 0.25)
            return reason == .cooldown ? .cooldown(retry) : .pending(reason, retry)
        case 408, 429, 502, 503, 504:
            if let delay = DownloadStream.backoff(response) ?? RetryAfterParser.advertised(by: response) {
                return .cooldown(delay)
            }
            return response.statusCode == 429 ? .cooldown(300) : .busy
        default: return .unavailable
        }
    }

    var retryDelay: TimeInterval? {
        switch self {
        case .unavailable: return nil
        case .busy: return 0.25
        case .renewed: return 0
        case .pending(_, let seconds), .cooldown(let seconds): return seconds.isFinite && seconds > 0 ? seconds : nil
        }
    }
}

/// One destination per player. OSC sequence numbers increase for the life
/// of the script, including after a leave or a file replacement.
struct SceneHover: Sendable {
    enum Phase: Equatable, Sendable { case idle, local, reserve, delayed, remote, settled }
    enum Admission: Equatable, Sendable { case ignore, reserve, delay(Double), start }

    private(set) var request: ScenePreviewRequest?
    private(set) var phase = Phase.idle
    private(set) var attempts = 0
    private(set) var superseded = 0
    private(set) var retries = 0
    private var highestID = 0
    private var began = 0.0
    private var localMS = 0
    private var waitingSince = 0.0
    private var waited = 0.0
    private var retryAt = -Double.infinity
    private var cooldownUntil = -Double.infinity
    private var window = PreviewReadWindow(capacity: SceneReadScheduler.capacity)

    mutating func replace(with next: ScenePreviewRequest, at now: Double, sameCue: Bool = false) -> Bool {
        guard next.id > highestID else { return false }
        if sameCue, let prior = request {
            // Moving within a known cue cannot reset its retry budget.
            window.finish(prior.id)
            highestID = next.id
            request = next
            return true
        }
        if phase != .idle && phase != .settled { superseded += 1 }
        cancel()
        highestID = next.id
        request = next
        phase = .local
        began = now
        return true
    }

    mutating func resumeLocalIfNeeded() {
        if phase == .reserve && attempts == 0 { phase = .local }
    }

    mutating func join(attempt: Int) {
        guard request != nil else { return }
        phase = .remote
        attempts = attempt
    }

    mutating func cancel() {
        if let request { window.finish(request.id) }
        request = nil
        phase = .idle
        attempts = 0
        localMS = 0
        waitingSince = 0
        waited = 0
        retryAt = -.infinity
    }

    mutating func resetSource() {
        cancel()
        window = PreviewReadWindow(capacity: SceneReadScheduler.capacity)
        cooldownUntil = -.infinity
    }

    func remoteDelay(at now: Double) -> Double {
        max(window.delay(at: now), retryAt - now, cooldownUntil - now)
    }

    func coolingDown(at now: Double) -> Bool { now < cooldownUntil }

    /// Reassess the reserve after every delayed wake. When admission is
    /// immediate, one worker owns the entire local-first read through decode.
    mutating func admit(_ target: ScenePreviewRequest, ready: Bool, at now: Double) -> Admission {
        guard target == request, phase == .local || phase == .reserve || phase == .delayed,
              attempts < 2 else { return .ignore }
        if phase == .local {
            localMS = Self.milliseconds(now - began)
            waitingSince = now
        }
        guard ready else {
            phase = .reserve
            return .reserve
        }
        let delay = remoteDelay(at: now)
        if delay > 0 {
            phase = .delayed
            return .delay(delay)
        }
        phase = .remote
        attempts += 1
        if attempts == 2 { retries += 1 }
        waited += max(0, now - waitingSince)
        _ = window.start(target.id, at: now)
        return .start
    }

    mutating func respectCooldown(_ reason: PreviewMiss, at now: Double) {
        if case .cooldown(let delay) = reason, delay.isFinite {
            cooldownUntil = max(cooldownUntil, now + delay)
        }
    }

    mutating func miss(_ target: ScenePreviewRequest, reason: PreviewMiss, at now: Double) -> Bool {
        guard target == request, phase == .remote else { return false }
        window.finish(target.id)
        respectCooldown(reason, at: now)
        guard attempts == 1, let delay = reason.retryDelay else {
            phase = .settled
            return false
        }
        retryAt = now + delay
        waitingSince = now
        phase = .delayed
        return true
    }

    mutating func finish(_ target: ScenePreviewRequest, at now: Double) {
        guard target == request else { return }
        window.finish(target.id)
        if phase == .local { localMS = Self.milliseconds(now - began) }
        phase = .settled
    }

    private static func milliseconds(_ seconds: Double) -> Int {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return Int(min(seconds * 1000, Double(Int32.max)))
    }

    /// Keep the original six fields first. All remaining values are monotonic
    /// durations or counts, never media metadata, paths or account information.
    func timing(frame: (any SceneFrameInfo)?, at now: Double, moves: UInt64, activity: UInt64) -> String {
        let source: String
        switch frame?.source {
        case "memory", "saved", "timeline", "cache", "disk", "network", "lite", "sheet":
            source = frame?.source ?? "miss"
        default: source = "miss"
        }
        let elapsed = Self.milliseconds(now - began)
        let waitMS = Self.milliseconds(waited)
        return "\(request?.id ?? 0)|\(source)|\(elapsed)|\(frame?.requestMS ?? 0)|\(frame?.decodeMS ?? 0)|\(frame?.bytesIn ?? 0)"
            + "|\(localMS)|\(waitMS)|\(attempts)|\(retries)|\(superseded)|\(moves)|\(activity)"
    }
}

protocol SceneFrameInfo {
    var source: String { get }
    var requestMS: Int { get }
    var decodeMS: Int { get }
    var bytesIn: Int { get }
}

/// Main-actor lookups never wait behind a codec, archive, or network task.
/// Images have their own bounded backing stores, including cropped sprites.
struct SceneImageCache {
    private struct Entry {
        let start: Double
        let rendition: UUID?
        let picture: ScenePreview.Picture
    }

    private var entries: [Entry] = []
    private(set) var bytes = 0
    var count: Int { entries.count }
    let byteLimit: Int
    let countLimit: Int

    init(byteLimit: Int = 24 * 1024 * 1024, countLimit: Int = 160) {
        self.byteLimit = max(0, byteLimit)
        self.countLimit = max(0, countLimit)
    }

    mutating func insert(_ picture: ScenePreview.Picture, at time: Double, rendition: UUID?) {
        guard picture.bytes > 0, picture.bytes <= byteLimit, countLimit > 0,
              picture.cue?.contains(time) != false else { return }
        let start = picture.cue?.lowerBound ?? time
        if let prior = entries.lastIndex(where: { $0.start == start && $0.rendition == rendition }) {
            bytes -= entries.remove(at: prior).picture.bytes
        }
        while bytes > byteLimit - picture.bytes || entries.count >= countLimit {
            bytes -= entries.removeFirst().picture.bytes
        }
        entries.append(Entry(start: start, rendition: rendition, picture: picture))
        bytes += picture.bytes
    }

    mutating func lookup(at time: Double, rendition: UUID?, plan: SceneTimeline? = nil) -> ScenePreview.Picture? {
        guard let index = entries.lastIndex(where: {
            guard $0.rendition == rendition else { return false }
            guard let span = $0.picture.cue else { return $0.start == time }
            guard span.contains(time) else { return false }
            if let plan, plan.small == $0.picture.small { return plan.cue(at: time) == span }
            return true
        }) else { return nil }
        if index != entries.count - 1 {
            let recent = entries.remove(at: index)
            entries.append(recent)
        }
        guard let picture = entries.last?.picture else { return nil }
        return ScenePreview.Picture(picture.image, source: "memory", cue: picture.cue, small: picture.small,
                                    allocation: picture.bytes)
    }

    mutating func removeAll() {
        entries.removeAll()
        bytes = 0
    }
}

enum SceneInterruption: CaseIterable, Sendable {
    case leave, seek, hidden, reserve, source, memoryPressure
}

/// One replaceable destination, two independently owned reads. There is no
/// queue of intermediate points. At capacity a completion wakes the latest
/// destination, so even a long continuous sweep cannot starve the decoder.
struct SceneReadScheduler {
    struct Key: Hashable, Sendable {
        let generation: UInt64
        let rendition: UUID?
        let start: Double
    }

    private struct Flight {
        let request: ScenePreviewRequest
        let attempt: Int // 0 is the local probe, 1 and 2 are remote attempts.
        let task: Task<Void, Never>
    }

    static let capacity = 2
    private(set) var generation: UInt64 = 0
    private(set) var desired: Key?
    private var active: [Key: Flight] = [:]
    private var lastProbe = -Double.infinity
    var plan: SceneTimeline?
    var images = SceneImageCache()
    var count: Int { active.count }
    var full: Bool { count >= Self.capacity }
    var joinedAttempt: Int? { desired.flatMap { active[$0]?.attempt } }

    func key(for request: ScenePreviewRequest, rendition: UUID?, knownCue: Range<Double>? = nil) -> Key {
        let span = knownCue ?? plan.flatMap { $0.small == (rendition != nil) ? $0.cue(at: request.time) : nil }
        // A plan may arrive after an unindexed read was admitted.
        if let span, let existing = active.first(where: {
            $0.key.rendition == rendition && span.contains($0.value.request.time)
        }) { return existing.key }
        return Key(generation: generation, rendition: rendition, start: span?.lowerBound ?? request.time)
    }

    mutating func select(_ key: Key) { desired = key }

    /// The cue that holds this position, once the index or a finished picture
    /// has named it. Until then a key may carry only the bare position.
    mutating func resolved(_ key: Key, at time: Double) -> Key? {
        var span: Range<Double>?
        if let plan, plan.small == (key.rendition != nil) { span = plan.cue(at: time) }
        if span == nil { span = images.lookup(at: time, rendition: key.rendition)?.cue }
        guard let cue = span else { return nil }
        return Key(generation: generation, rendition: key.rendition, start: cue.lowerBound)
    }

    func probeDelay(at now: Double) -> Double { max(0, lastProbe + PreviewReadWindow.spacing - now) }

    @MainActor
    @discardableResult
    mutating func start(_ key: Key, request: ScenePreviewRequest, attempt: Int, at now: Double,
                        read: @escaping @MainActor @Sendable () async -> Void) -> Bool {
        guard key == desired, key.generation == generation, !full, active[key] == nil else { return false }
        if attempt <= 1 { lastProbe = now }
        let task = Task { @MainActor in
            guard !Task.isCancelled else { return }
            await read()
        }
        active[key] = Flight(request: request, attempt: attempt, task: task)
        return true
    }

    mutating func finish(_ key: Key, request: ScenePreviewRequest, picture: ScenePreview.Picture? = nil) -> Bool {
        guard active[key]?.request == request else { return false }
        active.removeValue(forKey: key)
        // Retiring a passed read still warms its exact interval. A cancelled
        // or replaced worker no longer owns the entry and cannot repopulate it.
        if let picture { images.insert(picture, at: request.time, rendition: key.rendition) }
        return true
    }

    mutating func cancelAll(_ reason: SceneInterruption = .leave) {
        for flight in active.values { flight.task.cancel() }
        active.removeAll()
        lastProbe = -.infinity
        // A reserve wake may resume the held target. All other boundaries
        // require fresh pointer input before a frame can be shown.
        if reason != .reserve { desired = nil }
        if reason == .source { generation &+= 1 }
        if reason == .source || reason == .memoryPressure {
            plan = nil
            images.removeAll()
        }
    }
}

/// Decides when a resting pointer earns its one `warm=1` request. A click
/// usually follows a dwell, and the seek then starts from local bytes. The
/// caller supplies the clock and owns the timer.
struct SceneWarmDwell {
    typealias Key = SceneReadScheduler.Key

    enum Step: Equatable {
        case idle
        /// Rested long enough, but the cue cannot be warmed yet.
        case hold
        case wait(Double)
        case send(Key)
    }

    static let threshold = 0.220
    static let minimumReserve = 8.0
    private var resting: (key: Key, since: Double)?
    private var sent = Set<Key>()

    /// `resolved` is the hovered cue, or nil while it is unknown or its own
    /// thumbnail still needs the connection. A cue counts as sent even if the
    /// helper then declines, so lingering can never repeat a request.
    mutating func step(on hovered: Key, resolved: Key?, reserve: Double, seeking: Bool, at now: Double) -> Step {
        guard !seeking, reserve >= Self.minimumReserve, !sent.contains(resolved ?? hovered) else {
            cancel()
            return .idle
        }
        if resting?.key != hovered { resting = (hovered, now) }
        let left = (resting?.since ?? now) + Self.threshold - now
        if left > 0 { return .wait(left) }
        guard let resolved else { return .hold }
        cancel()
        sent.insert(resolved)
        return .send(resolved)
    }

    /// Leaving the cue in any way makes the next dwell start from zero.
    mutating func cancel() { resting = nil }
}

/// Native playback consumes pictures directly. The file adapter is retained
/// for standalone OSC clients and offline frame-accuracy fixtures.
actor ScenePreview {
    static func mayFetch(paused: Bool, buffering: Bool, seeking: Bool, ahead: Double?, rate: Double,
                         growing: Bool = false, helperAhead: Double? = nil, advancing: Bool = false) -> Bool {
        let minimum: Double = growing ? 4 : 8
        guard !buffering, !seeking else { return false }
        if paused || advancing || (ahead ?? 0) >= minimum * max(1, rate) { return true }
        // The decoder can hit its byte cap on a remux. In that case a
        // separate contiguous reserve at the helper can carry playback.
        guard let ahead, ahead >= 0.75, rate > 0, rate <= 1,
              let helperAhead, helperAhead.isFinite else { return false }
        return helperAhead >= 4
    }

    static func cueRange(start: String?, end: String?, time: Double) -> Range<Double>? {
        guard let start, let end, let a = Double(start), let b = Double(end) else { return nil }
        return SceneTimeline.interval(from: a, to: b, containing: time)
    }

    // Compressed 4K intra frames can exceed 1 MiB. This is an in-flight
    // packet bound (including codec headers), not the decoded bitmap cache.
    static let packetLimit = 6 * 1024 * 1024 + 192 * 1024 + 64
    static let byteLimit = 3 * 1024 * 1024
    // File-backed standalone fixtures retain one bitmap per verified cue.
    // Native playback uses SceneImageCache instead.
    static let indexedLimit = 256
    private let decoder = SceneFrameDecoder()
    private var decoderExpiry: Task<Void, Never>?
    private static let heldSheetLimit = 768 * 1024
    private static let opacities = [255, 212, 236, 249]

    enum Input: Equatable, Sendable {
        case none
        case file(URL)
        case proxy(URL)
    }

    struct Picture: Sendable, SceneFrameInfo {
        let image: CGImage
        let bytes: Int
        let source: String
        let cue: Range<Double>?
        let small: Bool
        let requestMS: Int
        let decodeMS: Int
        let bytesIn: Int

        init(_ image: CGImage, source: String, cue: Range<Double>? = nil, small: Bool = false,
             requestMS: Int = 0, decodeMS: Int = 0, bytesIn: Int = 0, allocation: Int = 0) {
            self.image = image
            bytes = max(allocation, image.bytesPerRow * image.height)
            self.source = source
            self.cue = cue
            self.small = small
            self.requestMS = requestMS
            self.decodeMS = decodeMS
            self.bytesIn = bytesIn
        }
    }

    struct Frame: Sendable, SceneFrameInfo {
        let url: URL
        let bytes: Int
        let source: String
        let cue: Range<Double>?
        let requestMS: Int
        let decodeMS: Int
        let bytesIn: Int
    }

    private struct Key: Hashable {
        let time: Double
        let width: Int
        let height: Int
    }

    typealias Renew = @MainActor @Sendable () async -> Bool
    typealias PacketRead = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    private let packetRead: PacketRead?
    private var boundInput: Input?
    private var boundSheet: ScenePreviewSheet?
    private var destination: ScenePreviewRequest?
    private var admitted = Set<ScenePreviewRequest>()
    private var invalidatedThrough = 0
    private struct ArchiveOwner: Equatable {
        let profile: UUID
        let item: String
        let key: String?
        let size: Int64?
        let duration: Double
    }

    private var archiveOwner: ArchiveOwner?
    private var archive: SceneArchive?
    private var archiveWrite: Task<Void, Never>?

    init(packetRead: PacketRead? = nil) {
        self.packetRead = packetRead
    }

    /// A worker is never transferred to a different file, proxy or sidecar.
    /// A memory-only probe may omit the input once a worker has been bound.
    private func accepts(_ input: Input, sheet: ScenePreviewSheet?) -> Bool {
        guard !closed, !Task.isCancelled else { return false }
        if input == .none && sheet == nil { return true }
        if let boundInput { return boundInput == input && boundSheet == sheet }
        boundInput = input
        boundSheet = sheet
        return true
    }

    private func begin(_ request: ScenePreviewRequest, input: Input, sheet: ScenePreviewSheet?) -> Bool {
        guard request.id > invalidatedThrough,
              destination.map({ $0 == request || $0.id < request.id }) ?? true,
              accepts(input, sheet: sheet) else { return false }
        destination = request
        return true
    }

    /// A nil owner is reserved for the separate background decoder.
    private func current(_ owner: ScenePreviewRequest?) -> Bool {
        guard !closed, !Task.isCancelled else { return false }
        guard let owner else { return true }
        return owner.id > invalidatedThrough && (owner == destination || admitted.contains(owner))
    }

    func configure(proxy: URL, profile: UUID, item: String, duration: Double,
                   size: Int64?, key: String?, cache: ResponseCache = .shared) async -> String {
        let owner = ArchiveOwner(profile: profile, item: item, key: key, size: size, duration: duration)
        guard !closed, !Task.isCancelled, archiveOwner == nil || archiveOwner == owner,
              var parts = URLComponents(url: proxy, resolvingAgainstBaseURL: false),
              parts.scheme == "http", parts.host == "127.0.0.1",
              accepts(.proxy(proxy), sheet: nil) else { return "disabled" }
        archiveOwner = owner
        // Install the scoped fallback immediately, then upgrade to content
        // identity without issuing a network read or moving the playhead.
        archive = SceneArchive(profile: profile, item: item, key: key, size: size, duration: duration, cache: cache)
        parts.path = "/stream"
        parts.query = nil
        if let url = parts.url {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 0.5)
            request.setValue("1", forHTTPHeaderField: "X-NVP-Cache-Only")
            request.setValue("bytes=0-65535", forHTTPHeaderField: "Range")
            if let (data, http) = try? await readLoopback(request),
               !closed, !Task.isCancelled, archiveOwner == owner, http.statusCode == 206,
               let range = http.value(forHTTPHeaderField: "Content-Range"),
               let matched = SceneArchive.fromPrefix(data, contentRange: range, profile: profile, item: item,
                                                     duration: duration, advertised: size, cache: cache) {
                archive = matched
                return "content"
            }
        }
        guard !closed, !Task.isCancelled else { return "disabled" }
        return archive == nil ? "disabled" : "key"
    }

    // Only one small header read, after startup. The helper enforces the
    // same playback and provider checks as other background work.
    func prime(_ proxy: URL) async {
        guard !closed, !Task.isCancelled, boundInput == nil || boundInput == .proxy(proxy),
              var parts = URLComponents(url: proxy, resolvingAgainstBaseURL: false),
              parts.scheme == "http", parts.host == "127.0.0.1" else { return }
        parts.path = "/scene-preview/prime"
        parts.query = nil
        guard let url = parts.url else { return }
        _ = try? await readLoopback(URLRequest(url: url, timeoutInterval: 2))
    }

    /// Asks the helper to keep the bytes that a seek to this position would
    /// read first. Its reply repeats the thumbnail, which is not needed here.
    /// The result is how many more bytes are on their way to the helper.
    @discardableResult
    func warm(_ proxy: URL, at time: Double) async -> Int? {
        guard !closed, !Task.isCancelled, boundInput == nil || boundInput == .proxy(proxy),
              var parts = URLComponents(url: proxy, resolvingAgainstBaseURL: false),
              parts.scheme == "http", parts.host == "127.0.0.1" else { return nil }
        parts.path = "/scene-preview/interactive/\(time)"
        parts.query = "warm=1"
        guard let url = parts.url else { return nil }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3.5)
        guard let (_, response) = try? await readLoopback(request), response.statusCode == 200 else { return nil }
        return response.value(forHTTPHeaderField: "X-Fastio-Warm-Bytes").flatMap { Int($0) }
    }

    // The background reader has its own decoder so a slow 4K decode
    // cannot occupy the actor serving an actual hover.
    private var builder: ScenePreview?
    private var plan: SceneTimeline?
    private var order: [Int] = []
    private var cursor = 0
    private var readyCount = 0
    private var failed = Set<Int>()
    private var storedBytes = 0
    private var fetchedBytes = 0
    private var lastPlanCheck = -Double.infinity
    private var nextBuild = -Double.infinity
    private var failureCount = 0

    private func planFor(_ proxy: URL, token: UUID?) async -> SceneTimeline? {
        guard !closed, !Task.isCancelled, boundInput == .proxy(proxy),
              var parts = URLComponents(url: proxy, resolvingAgainstBaseURL: false),
              parts.scheme == "http", parts.host == "127.0.0.1" else { return nil }
        parts.path = "/scene-preview/plan/" + (token?.uuidString ?? "main")
        parts.query = nil
        guard let url = parts.url,
              let (data, response) = try? await readLoopback(URLRequest(url: url, timeoutInterval: 1)),
              !closed, !Task.isCancelled, response.statusCode == 200, data.count < 2_000_000,
              let timeline = try? JSONDecoder().decode(SceneTimeline.self, from: data),
              timeline.small == (token != nil), timeline.valid else { return nil }
        return timeline
    }

    /// Read only the helper's resident cue index, independently of archive
    /// setup and the optional background preparation pass.
    func hoverPlan(_ proxy: URL, token: UUID?) async -> SceneTimeline? {
        guard accepts(.proxy(proxy), sheet: nil) else { return nil }
        if let plan, plan.small == (token != nil) { return plan }
        guard let fresh = await planFor(proxy, token: token), !Task.isCancelled, !closed else { return nil }
        install(fresh)
        return fresh
    }

    private func install(_ fresh: SceneTimeline) {
        order.removeAll()
        cursor = 0
        readyCount = 0
        failed.removeAll()
        failureCount = 0
        plan = fresh
    }

    private func materialize(proxy: URL, cue: Range<Double>, token: UUID?,
                             archive: SceneArchive) async -> (jpeg: Int, transfer: Int)? {
        let t = cue.lowerBound + min(0.01, (cue.upperBound - cue.lowerBound) / 2)
        guard !closed, !Task.isCancelled,
              let sample = try? await sample(.proxy(proxy), at: t, network: true,
                                             token: token, renew: nil, preparing: true),
              !Task.isCancelled, !closed, sample.cue == cue else { return nil }
        let size = await archive.save(sample.image, at: t, cue: cue, planned: true, small: token != nil)
        guard !Task.isCancelled, !closed else { return nil }
        return size > 0 ? (size, sample.source == "cache" ? 0 : sample.bytesIn) : nil
    }

    // Called by the existing player heartbeat. The caller cancels this
    // task on pointer entry, buffer loss, seek, source change or teardown.
    func prepareTimeline(_ proxy: URL, position: Double, token: UUID?, indexOnly: Bool) async -> String? {
        guard !closed, !Task.isCancelled, boundInput == .proxy(proxy), let archive else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= nextBuild else { return nil }
        if plan == nil || (token != nil && plan?.small == false && now - lastPlanCheck >= 10) {
            lastPlanCheck = now
            var fresh: SceneTimeline?
            if let token { fresh = await planFor(proxy, token: token) }
            guard !closed, !Task.isCancelled else { return nil }
            if fresh == nil && plan == nil { fresh = await planFor(proxy, token: nil) }
            guard !closed, !Task.isCancelled else { return nil }
            if let fresh { install(fresh) }
        }
        guard let plan else { return nil }
        // By default only read the helper's cue table and consult existing
        // saved pictures on demand. No generation, scanning or media reads.
        if indexOnly { return "0|\(plan.times.count)|\(plan.small ? "720p" : "main")|0" }
        if order.isEmpty { order = plan.order(around: position) }
        guard cursor < order.count,
              storedBytes < 64 * 1024 * 1024, fetchedBytes < 3_000_000_000 else { return nil }
        if builder == nil { builder = ScenePreview(packetRead: packetRead) }
        guard let builder else { return nil }
        // Skip saved cues in batches. Limit origin work to a single new
        // primary image or two 720p images on each healthy heartbeat.
        var attempts = 0
        for _ in 0..<32 {
            guard !closed, !Task.isCancelled, cursor < order.count else { break }
            let index = order[cursor]
            guard let cue = plan.cue(index) else { cursor += 1; continue }
            let existing = await archive.read(at: cue.lowerBound, planned: cue, small: plan.small)
            guard !closed, !Task.isCancelled else { return nil }
            if existing != nil {
                readyCount += 1
                cursor += 1
                continue
            }
            let result = await builder.materialize(proxy: proxy, cue: cue, token: plan.small ? token : nil, archive: archive)
            guard !closed, !Task.isCancelled else { return nil }
            cursor += 1
            if let result {
                storedBytes += result.jpeg
                fetchedBytes += result.transfer
                readyCount += 1
                failureCount = 0
            } else {
                if failed.insert(index).inserted { order.append(index) }
                failureCount += 1
                nextBuild = ProcessInfo.processInfo.systemUptime + min(30, pow(2.0, Double(min(failureCount, 5))) * 0.5)
                break
            }
            attempts += 1
            if attempts >= (plan.small ? 2 : 1) { break }
        }
        return "\(readyCount)|\(plan.times.count)|\(plan.small ? "720p" : "main")|\(fetchedBytes)"
    }

    private var failedRendition: UUID?
    private var lastRenewal: ContinuousClock.Instant?
    private var root: URL?
    private var closed = false
    private var cache: [Key: Frame] = [:]
    private var recent: [Key] = []
    private var retained = 0
    private var indexedCount = 0
    private var sidecars: [(URL, Data)] = []
    private var sheetMiss: [Int: PreviewMiss] = [:]
    private static let loopback: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 4
        config.urlCache = nil
        return URLSession(configuration: config, delegate: SourceRedirectPolicy(), delegateQueue: nil)
    }()

    private func readLoopback(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard !closed, !Task.isCancelled else { throw CancellationError() }
        if let packetRead { return try await packetRead(request) }
        let (body, response) = try await Self.loopback.data(for: request)
        guard !closed, !Task.isCancelled, let http = response as? HTTPURLResponse else { throw PreviewMiss.unavailable }
        return (body, http)
    }

    /// Keep a one-shot entry point for offline playback and frame fixtures.
    func frame(_ request: ScenePreviewRequest, input: Input, sheet: ScenePreviewSheet?,
               network: Bool, token: UUID? = nil, renew: Renew? = nil) async -> Frame? {
        let local = await localFrame(request, input: input, sheet: sheet)
        guard current(request) else { return nil }
        if let local { return local }
        guard network else { return nil }
        return try? await remoteFrame(request, input: input, sheet: sheet, token: token, renew: renew)
    }

    private func memoryFrame(_ request: ScenePreviewRequest) -> Frame? {
        let key = Key(time: request.time, width: request.width, height: request.height)
        guard let hit = recent.last(where: { candidate in
            guard candidate.width == key.width, candidate.height == key.height,
                  let frame = cache[candidate] else { return false }
            guard let span = frame.cue else { return candidate == key }
            return span.contains(request.time) && matchesPlan(span, at: request.time, source: frame.source)
        }), let frame = cache[hit] else { return nil }
        recent.removeAll { $0 == hit }
        recent.append(hit)
        return Frame(url: frame.url, bytes: frame.bytes, source: "memory", cue: frame.cue,
                     requestMS: 0, decodeMS: 0, bytesIn: 0)
    }

    /// Alternate renditions have their own index. Require exact agreement
    /// whenever the corresponding index is known, including for older saves.
    private func matchesPlan(_ span: Range<Double>, at time: Double, source: String) -> Bool {
        guard let plan, plan.small == (source == "lite") else { return true }
        return plan.cue(at: time) == span
    }

    /// Actor reentrancy overlaps HTTP waits but serializes codec access.
    /// Each admitted operation retains its own ownership across awaits.
    func picture(_ request: ScenePreviewRequest, input: Input, sheet: ScenePreviewSheet?,
                 network: Bool, token: UUID? = nil, warm: Bool = false, renew: Renew? = nil) async throws -> Picture? {
        guard request.id > invalidatedThrough, accepts(input, sheet: sheet),
              admitted.count < SceneReadScheduler.capacity, admitted.insert(request).inserted else { return nil }
        defer { admitted.remove(request) }
        let result: Picture?
        // An admitted pipeline may outlive its pointer position, including
        // while it awaits the archive. The interactive helper checks resident
        // bytes first, so it needs no separate cache-only round trip.
        let local = await localPicture(request, input: input, sheet: sheet, probeProxy: !network)
        if network, local == nil, current(request) {
            result = try await remotePicture(request, input: input, sheet: sheet, token: token,
                                             warm: warm, renew: renew)
        } else {
            result = local
        }
        guard current(request), let result else { return nil }
        saveToArchive(result, at: request.time)
        return result
    }

    /// The file adapter is never used by EmbeddedPlaybackSession.
    func localFrame(_ request: ScenePreviewRequest, input: Input, sheet: ScenePreviewSheet?) async -> Frame? {
        guard begin(request, input: input, sheet: sheet) else { return nil }
        if let hit = memoryFrame(request) { return hit }
        guard let result = await localPicture(request, input: input, sheet: sheet) else { return nil }
        return store(request, picture: result)
    }

    /// A cropped sprite can retain an entire sheet and an archive JPEG can
    /// defer decoding until display. Materialize just the thumbnail off-main.
    private static func still(_ image: CGImage, source: String, cue: Range<Double>? = nil,
                              small: Bool = false) -> Picture? {
        let factor = min(1, 320.0 / Double(image.width), 180.0 / Double(image.height))
        let w = max(1, Int((Double(image.width) * factor).rounded()))
        let h = max(1, Int((Double(image.height) * factor).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                                        | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let frame = context.makeImage() else { return nil }
        return Picture(frame, source: source, cue: cue, small: small)
    }

    /// A remote sheet may use already held bytes, but cannot delay an archive hit.
    private func localPicture(_ request: ScenePreviewRequest, input: Input, sheet: ScenePreviewSheet?,
                              probeProxy: Bool = true) async -> Picture? {
        if let preferred = sheet ?? localSheet(input) {
            let still = await preferred.image(at: request.time) { @Sendable [self] raw, limit in
                await self.readSheet(raw, limit: limit, network: false, owner: request)
            }
            guard current(request) else { return nil }
            if let still { return Self.still(still, source: "sheet") }
        }
        if case .proxy = input, let archive {
            if let plan, let span = plan.cue(at: request.time) {
                let ready = await archive.read(at: request.time, planned: span, small: plan.small)
                guard current(request) else { return nil }
                if let ready { return Self.still(ready.0, source: "timeline", cue: ready.1, small: plan.small) }
            }
            let saved = await archive.read(at: request.time)
            guard current(request) else { return nil }
            if let saved, matchesPlan(saved.1, at: request.time, source: "saved") {
                return Self.still(saved.0, source: "saved", cue: saved.1)
            }
        }
        guard input != .none, current(request) else { return nil }
        if case .proxy = input, !probeProxy { return nil }
        return try? await sample(input, at: request.time, network: false, token: nil, renew: nil, owner: request)
    }

    /// A single admitted attempt. The caller owns all retry and reserve
    /// decisions, including the fallback from an unusable small rendition.
    func remoteFrame(_ request: ScenePreviewRequest, input: Input, sheet: ScenePreviewSheet?,
                     token: UUID? = nil, renew: Renew? = nil) async throws -> Frame? {
        guard begin(request, input: input, sheet: sheet) else { return nil }
        if let hit = memoryFrame(request) { return hit }
        guard let result = try await remotePicture(request, input: input, sheet: sheet, token: token, renew: renew)
        else { return nil }
        return store(request, picture: result)
    }

    private func remotePicture(_ request: ScenePreviewRequest, input: Input, sheet: ScenePreviewSheet?,
                               token: UUID?, warm: Bool = false, renew: Renew?) async throws -> Picture? {
        if let sheet {
            defer { sheetMiss[request.id] = nil }
            let still = await sheet.image(at: request.time) { @Sendable [self] raw, limit in
                await self.readSheet(raw, limit: limit, network: true, owner: request)
            }
            guard current(request) else { return nil }
            if let still { return Self.still(still, source: "sheet") }
            if let miss = sheetMiss[request.id] { throw miss }
        }
        guard case .proxy = input, current(request) else { return nil }
        return try await sample(input, at: request.time, network: true, token: token, renew: renew, warm: warm,
                                owner: request)
    }

    private func saveToArchive(_ picture: Picture, at time: Double) {
        if let archive, let cue = picture.cue, picture.source == "cache" || picture.source == "network" {
            archiveWrite?.cancel()
            archiveWrite = Task(priority: .utility) { _ = await archive.save(picture.image, at: time, cue: cue) }
        }
    }

    private func store(_ request: ScenePreviewRequest, picture: Picture) -> Frame? {
        let image = picture.image, cue = picture.cue
        guard current(request), cue?.contains(request.time) != false, let directory = directory(),
              let bitmap = Self.bitmap(image, width: request.width, height: request.height,
                                       single: cue != nil), !Task.isCancelled else { return nil }
        let url = directory.appendingPathComponent(UUID().uuidString + (cue == nil ? ".bgra" : ".still.bgra"))
        guard (try? bitmap.write(to: url, options: .atomic)) != nil else { return nil }
        guard !Task.isCancelled else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        let key = Key(time: request.time, width: request.width, height: request.height)
        let frame = Frame(url: url, bytes: bitmap.count, source: picture.source, cue: cue,
                          requestMS: picture.requestMS, decodeMS: picture.decodeMS, bytesIn: picture.bytesIn)
        saveToArchive(picture, at: request.time)
        remove(key)
        if cue != nil { indexedCount += 1 } else { retained += frame.bytes }
        cache[key] = frame
        recent.append(key)
        while indexedCount > Self.indexedLimit, let oldest = recent.first(where: { cache[$0]?.cue != nil }) {
            remove(oldest)
        }
        while retained > Self.byteLimit, let oldest = recent.first(where: { cache[$0]?.cue == nil }) {
            remove(oldest)
        }
        return frame
    }

    private func directory() -> URL? {
        if let root { return root }
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastio-scene-" + UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            root = path
            return path
        } catch { return nil }
    }

    private func remove(_ key: Key) {
        recent.removeAll { $0 == key }
        if let frame = cache.removeValue(forKey: key) {
            if frame.cue != nil { indexedCount -= 1 } else { retained -= frame.bytes }
            try? FileManager.default.removeItem(at: frame.url)
        }
    }

    private func cancelAuxiliaryWork(keepWarm: Bool = false) {
        archiveWrite?.cancel()
        archiveWrite = nil
        // A brief trip off the rail should not throw away codec state.
        // Leave the ten-second expiry armed until close or memory pressure.
        if keepWarm { return }
        decoderExpiry?.cancel()
        decoderExpiry = nil
        decoder.close()
    }

    func cancelOutstanding(through id: Int) async {
        invalidatedThrough = max(invalidatedThrough, id)
        // A leave can reach this actor after the next entry. Never retire
        // that newer destination or its pending archive write.
        admitted = admitted.filter { $0.id > invalidatedThrough }
        if (destination?.id ?? 0) <= invalidatedThrough && admitted.isEmpty {
            destination = nil
            cancelAuxiliaryWork(keepWarm: true)
        }
        await builder?.cancelAuxiliaryWork()
    }

    func releaseMemory() async {
        cancelAuxiliaryWork()
        sidecars.removeAll()
        await builder?.cancelAuxiliaryWork()
    }

    func close() async {
        closed = true
        destination = nil
        cancelAuxiliaryWork()
        let background = builder
        builder = nil
        plan = nil
        order.removeAll()
        indexedCount = 0
        archive = nil
        boundInput = nil
        boundSheet = nil
        admitted.removeAll()
        sheetMiss.removeAll()
        archiveOwner = nil
        if let root { try? FileManager.default.removeItem(at: root) }
        root = nil
        cache.removeAll()
        recent.removeAll()
        sidecars.removeAll()
        retained = 0
        await background?.close()
    }

    func cachedBytes() -> Int { cache.values.reduce(0) { $0 + $1.bytes } }

    private func localSheet(_ input: Input) -> ScenePreviewSheet? {
        guard case .file(let file) = input else { return nil }
        let base = file.deletingPathExtension()
        let bif = base.appendingPathExtension("bif")
        if FileManager.default.fileExists(atPath: bif.path) { return .bif(URLRequest(url: bif)) }
        let vtt = base.appendingPathExtension("vtt")
        return FileManager.default.fileExists(atPath: vtt.path) ? .vtt(URLRequest(url: vtt)) : nil
    }

    private func readSheet(_ raw: URLRequest, limit: Int, network: Bool, owner: ScenePreviewRequest) async -> Data? {
        guard current(owner), let url = raw.url else { return nil }
        if let cached = sidecars.first(where: { $0.0 == url })?.1 { return cached.count <= limit ? cached : nil }
        let data: Data?
        if url.isFileURL {
            if let file = try? FileHandle(forReadingFrom: url) {
                defer { try? file.close() }
                data = try? file.read(upToCount: limit + 1)
            } else { data = nil }
        } else {
            // External sheets do not pass through nvp. Borrow a shared
            // transfer slot only after all local lookups have missed.
            guard network, let host = url.host, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
            let blocked = await RateLimiter.shared.blockedFor(host: host)
            guard current(owner) else { return nil }
            if blocked > 0 {
                sheetMiss[owner.id] = .cooldown(blocked)
                return nil
            }
            do {
                let slot = try await MediaConnectionSlot.acquire(in: MediaConnectionSlot.sharedDirectory, for: url)
                guard current(owner) else { return nil }
                defer {
                    if Task.isCancelled { slot.retireAfterInterruption() }
                    withExtendedLifetime(slot) {}
                }
                var request = raw
                request.timeoutInterval = 1.5
                data = try await SourceHTTP.data(request, maximumBytes: limit)
            } catch {
                guard current(owner) else { return nil }
                if let delay = (error as? DownloadError)?.retryAfter {
                    sheetMiss[owner.id] = .cooldown(delay)
                } else if let failure = error as? SourceServiceError, case .http(let status) = failure,
                          status == 429 || (500...599).contains(status) {
                    let delay = await RateLimiter.shared.blockedFor(host: host)
                    guard current(owner) else { return nil }
                    sheetMiss[owner.id] = delay > 0 ? .cooldown(delay) : .busy
                } else if error is RateLimiter.WaitError {
                    sheetMiss[owner.id] = .busy
                }
                return nil
            }
        }
        guard current(owner), let data, data.count <= limit else { return nil }
        if data.count <= Self.heldSheetLimit {
            sidecars.append((url, data))
            while sidecars.reduce(0, { $0 + $1.1.count }) > Self.heldSheetLimit { sidecars.removeFirst() }
        }
        return data
    }

    private func packet(_ url: URL, network: Bool, renew: Renew?,
                        owner: ScenePreviewRequest?) async throws -> (Data, HTTPURLResponse)? {
        guard current(owner) else { return nil }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3.5)
        let data: Data, response: HTTPURLResponse
        do {
            (data, response) = try await readLoopback(request)
        } catch let error as URLError {
            guard network, current(owner),
                  [.timedOut, .networkConnectionLost, .cannotConnectToHost].contains(error.code) else { return nil }
            throw PreviewMiss.busy
        }
        guard current(owner) else { return nil }
        if response.statusCode == 200 { return (data, response) }
        guard network else { return nil }
        if response.statusCode == 410 {
            guard let renew, lastRenewal.map({ $0.duration(to: .now) >= .seconds(45) }) ?? true else { return nil }
            lastRenewal = .now
            guard await renew(), current(owner) else { return nil }
            throw PreviewMiss.renewed
        }
        throw PreviewMiss.http(response)
    }

    private func sample(_ input: Input, at time: Double, network: Bool, token: UUID?, renew: Renew?,
                        preparing: Bool = false, warm: Bool = false,
                        owner: ScenePreviewRequest? = nil) async throws -> Picture? {
        switch input {
        case .none: return nil
        case .file(let local):
            guard ["avi", "m4v", "mkv", "mov", "mp4", "mpeg", "mpg", "ts", "m2ts", "webm"]
                .contains(local.pathExtension.lowercased()),
                  let frame = SceneFrameDecoder.image(file: local, at: time) else { return nil }
            return Picture(frame, source: "disk")
        case .proxy(let proxy):
            guard var parts = URLComponents(url: proxy, resolvingAgainstBaseURL: false),
                  parts.scheme == "http", parts.host == "127.0.0.1" else { return nil }
            // The UI checks the active frame, pause, reserve and seek state
            // when issuing this request, and cancels if that state changes.
            let liveToken = token == failedRendition ? nil : token
            let mode: String
            if preparing {
                mode = token.map { "prepare-\($0.uuidString)" } ?? "available"
            } else {
                mode = network ? (liveToken.map { "lite-\($0.uuidString)" } ?? "interactive") : "cache"
            }
            parts.path = "/scene-preview/\(mode)/\(time)"
            // Only the playing file can be warmed, never a small rendition.
            parts.query = warm && mode == "interactive" ? "warm=1" : nil
            guard let url = parts.url else { return nil }
            let began = ProcessInfo.processInfo.systemUptime
            guard let (data, response) = try await packet(url, network: network && !preparing, renew: renew, owner: owner),
                  current(owner),
                  let source = response.value(forHTTPHeaderField: "X-Fastio-Preview"),
                  source == "cache" || (network && (source == "network" || (liveToken != nil && source == "lite"))),
                  let cue = Self.cueRange(start: response.value(forHTTPHeaderField: "X-Fastio-Cue-Start"),
                                          end: response.value(forHTTPHeaderField: "X-Fastio-Cue-End"), time: time),
                  matchesPlan(cue, at: time, source: source),
                  (1...Self.packetLimit).contains(data.count) else { return nil }
            let received = ProcessInfo.processInfo.systemUptime
            guard !closed, !Task.isCancelled else { return nil }
            decoderExpiry?.cancel()
            defer {
                decoderExpiry = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(10)) } catch { return }
                    await self?.retireDecoder()
                }
            }
            guard let frame = decoder.decode(data, container: response.value(forHTTPHeaderField: "X-Fastio-Container")) else {
                guard !preparing, source == "lite", !Task.isCancelled else { return nil }
                failedRendition = liveToken
                throw PreviewMiss.busy
            }
            guard !Task.isCancelled else { return nil }
            return Picture(frame, source: source, cue: cue, small: source == "lite",
                           requestMS: Int((received - began) * 1000),
                           decodeMS: Int((ProcessInfo.processInfo.systemUptime - received) * 1000),
                           bytesIn: data.count, allocation: SceneFrameDecoder.outputCapacity)
        }
    }

    private func retireDecoder() {
        guard !Task.isCancelled else { return }
        decoder.close()
    }

    static func bitmap(_ image: CGImage, width: Int, height: Int, single: Bool = false) -> Data? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                        | CGBitmapInfo.byteOrder32Little.rawValue),
              let pixels = context.data else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let radius = (CGFloat(width) * UpNextStill.radiusShare).rounded()
        let scale = max(CGFloat(width) / CGFloat(image.width), CGFloat(height) / CGFloat(image.height))
        let w = CGFloat(image.width) * scale, h = CGFloat(image.height) * scale
        let placement = CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
        context.addPath(CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.clip()
        context.interpolationQuality = .high
        let count = width * height * 4
        var bitmap = Data(capacity: count * (single ? 1 : opacities.count))
        // Premultiplied pixels over transparent black. Clear the full buffer
        // before drawing each variant so the rounded mask is applied once.
        for opacity in opacities.prefix(single ? 1 : opacities.count) {
            memset(pixels, 0, count)
            context.setAlpha(CGFloat(opacity) / 255)
            context.draw(image, in: placement)
            context.flush()
            bitmap.append(pixels.assumingMemoryBound(to: UInt8.self), count: count)
        }
        return bitmap
    }
}
