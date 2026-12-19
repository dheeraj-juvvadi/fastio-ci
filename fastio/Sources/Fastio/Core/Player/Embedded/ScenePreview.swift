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

    init?(_ payload: String?) {
        let fields = payload?.split(separator: "|") ?? []
        guard fields.count == 4, let id = Int(fields[0]), id > 0,
              let time = Double(fields[1]), (0...604800).contains(time),
              let width = Int(fields[2]), (16...320).contains(width),
              let height = Int(fields[3]), (9...180).contains(height) else { return nil }
        self.id = id
        self.time = time
        self.width = width
        self.height = height
    }
}

/// A sweep samples at most once per 80 ms, with only one pending
/// destination. Never leave a stopped pointer behind a full backlog.
struct PreviewReadWindow {
    static let capacity = 3
    private(set) var active: [Int] = []
    private var lastStart = -Double.infinity

    func delay(at now: Double) -> Double {
        // At capacity, keep the three reads alive while the pointer moves.
        // A new event replaces only the pending destination. Once movement
        // stops the last target can displace the oldest read after 100 ms.
        if active.count == Self.capacity { return max(0.10, lastStart + 0.25 - now) }
        return max(0, lastStart + 0.08 - now)
    }

    mutating func start(_ id: Int, at now: Double) -> Int? {
        let retired = active.count == Self.capacity ? active.removeFirst() : nil
        active.append(id)
        lastStart = now
        return retired
    }

    mutating func finish(_ id: Int) { active.removeAll { $0 == id } }
}

/// The files are bounded, store premultiplied BGRA and live only for the
/// selected source. mpv holds at most one scene bitmap at a time.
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
        guard let start, let end, let a = Double(start), let b = Double(end),
              a >= 0, a <= time, time < b, b.isFinite else { return nil }
        return a..<b
    }

    // Compressed 4K intra frames can exceed 1 MiB. This is an in-flight
    // packet bound (including codec headers), not the decoded bitmap cache.
    static let packetLimit = 6 * 1024 * 1024 + 192 * 1024 + 64
    static let byteLimit = 3 * 1024 * 1024
    // The proxy cache uses one premultiplied bitmap per verified cue.
    // It lives under the private per-movie directory, never in app history.
    static let indexedLimit = 256
    private let decoder = SceneFrameDecoder()
    private var decoderExpiry: Task<Void, Never>?
    private static let heldSheetLimit = 768 * 1024
    private static let opacities = [255, 212, 236, 249]

    enum Input: Sendable {
        case none
        case file(URL)
        case proxy(URL)
    }

    struct Frame: Sendable {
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
    private var archive: SceneArchive?

    func configure(proxy: URL, profile: UUID, item: String, duration: Double,
                   size: Int64?, key: String?) async -> String {
        guard !closed, !Task.isCancelled,
              var parts = URLComponents(url: proxy, resolvingAgainstBaseURL: false),
              parts.scheme == "http", parts.host == "127.0.0.1" else { return "disabled" }
        // Install the scoped fallback immediately, then upgrade to content
        // identity without issuing a network read or moving the playhead.
        archive = SceneArchive(profile: profile, item: item, key: key, size: size, duration: duration)
        parts.path = "/stream"
        parts.query = nil
        if let url = parts.url {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 0.5)
            request.setValue("1", forHTTPHeaderField: "X-NVP-Cache-Only")
            request.setValue("bytes=0-65535", forHTTPHeaderField: "Range")
            if let (data, response) = try? await Self.loopback.data(for: request),
               !closed, !Task.isCancelled, let http = response as? HTTPURLResponse, http.statusCode == 206,
               let range = http.value(forHTTPHeaderField: "Content-Range"),
               let matched = SceneArchive.fromPrefix(data, contentRange: range, profile: profile, item: item,
                                                     duration: duration, advertised: size) {
                archive = matched
                return "content"
            }
        }
        return archive == nil ? "disabled" : "key"
    }

    // Only one small header read, after startup. The helper enforces the
    // same playback and provider checks as other background work.
    func prime(_ proxy: URL) async {
        guard !closed, !Task.isCancelled, var parts = URLComponents(url: proxy, resolvingAgainstBaseURL: false),
              parts.scheme == "http", parts.host == "127.0.0.1" else { return }
        parts.path = "/scene-preview/prime"
        parts.query = nil
        guard let url = parts.url else { return }
        _ = try? await Self.loopback.data(for: URLRequest(url: url, timeoutInterval: 2))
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
        guard var parts = URLComponents(url: proxy, resolvingAgainstBaseURL: false),
              parts.scheme == "http", parts.host == "127.0.0.1" else { return nil }
        parts.path = "/scene-preview/plan/" + (token?.uuidString ?? "main")
        parts.query = nil
        guard let url = parts.url,
              let (data, response) = try? await Self.loopback.data(for: URLRequest(url: url, timeoutInterval: 1)),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count < 2_000_000,
              let timeline = try? JSONDecoder().decode(SceneTimeline.self, from: data),
              timeline.small == (token != nil), timeline.valid else { return nil }
        return timeline
    }

    private func timelineImage(at time: Double) async -> (CGImage, Range<Double>)? {
        guard let plan, let index = plan.index(at: time), let span = plan.cue(index) else { return nil }
        return await archive?.read(at: time, planned: span, small: plan.small)
    }

    private func materialize(proxy: URL, cue: Range<Double>, token: UUID?,
                             archive: SceneArchive) async -> (jpeg: Int, transfer: Int)? {
        let t = cue.lowerBound + min(0.01, (cue.upperBound - cue.lowerBound) / 2)
        guard !closed, !Task.isCancelled, let dir = directory(),
              let sample = await sample(.proxy(proxy), at: t, directory: dir, network: true,
                                        token: token, renew: nil, preparing: true),
              !Task.isCancelled, !closed, let actual = sample.2,
              abs(actual.lowerBound - cue.lowerBound) < 0.000_001,
              abs(actual.upperBound - cue.upperBound) < 0.000_001 else { return nil }
        let size = await archive.save(sample.0, at: t, cue: cue, planned: true, small: token != nil)
        return size > 0 ? (size, sample.1 == "cache" ? 0 : sample.5) : nil
    }

    // Called by the existing player heartbeat. The caller cancels this
    // task on pointer entry, buffer loss, seek, source change or teardown.
    func prepareTimeline(_ proxy: URL, position: Double, token: UUID?, indexOnly: Bool) async -> String? {
        guard !closed, !Task.isCancelled, let archive else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= nextBuild else { return nil }
        if plan == nil || (token != nil && plan?.small == false && now - lastPlanCheck >= 10) {
            lastPlanCheck = now
            var fresh: SceneTimeline?
            if let token { fresh = await planFor(proxy, token: token) }
            if fresh == nil && plan == nil { fresh = await planFor(proxy, token: nil) }
            guard !closed, !Task.isCancelled else { return nil }
            if let fresh {
                order.removeAll()
                cursor = 0
                readyCount = 0
                failed.removeAll()
                failureCount = 0
                plan = fresh
            }
        }
        guard let plan else { return nil }
        // By default only read the helper's cue table and consult existing
        // saved pictures on demand. No generation, scanning or media reads.
        if indexOnly { return "0|\(plan.times.count)|\(plan.small ? "720p" : "main")|0" }
        if order.isEmpty { order = plan.order(around: position) }
        guard cursor < order.count,
              storedBytes < 64 * 1024 * 1024, fetchedBytes < 3_000_000_000 else { return nil }
        if builder == nil { builder = ScenePreview() }
        guard let builder else { return nil }
        // Skip saved cues in batches. Limit origin work to a single new
        // primary image or two 720p images on each healthy heartbeat.
        var attempts = 0
        for _ in 0..<32 {
            guard !closed, !Task.isCancelled, cursor < order.count else { break }
            let index = order[cursor]
            guard let cue = plan.cue(index) else { cursor += 1; continue }
            if await archive.read(at: cue.lowerBound, planned: cue, small: plan.small) != nil {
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
    private static let loopback = URLSession(configuration: .ephemeral, delegate: SourceRedirectPolicy(), delegateQueue: nil)

    func frame(_ request: ScenePreviewRequest, input: Input, sheet: ScenePreviewSheet?,
               network: Bool, token: UUID? = nil, renew: Renew? = nil) async -> Frame? {
        guard !closed, !Task.isCancelled else { return nil }
        let key = Key(time: request.time, width: request.width, height: request.height)
        // Only reuse intervals supplied by the active source's seek index.
        // Rounding timestamps would show the wrong image across a keyframe boundary.
        if let hit = recent.last(where: { candidate in
            candidate == key || (candidate.width == key.width && candidate.height == key.height
                && cache[candidate]?.cue?.contains(request.time) == true)
        }), let frame = cache[hit] {
            recent.removeAll { $0 == hit }
            recent.append(hit)
            return frame
        }
        guard !closed, !Task.isCancelled, let directory = directory() else { return nil }
        let preferred = sheet ?? localSheet(input)
        let image: CGImage
        let source: String
        var cue: Range<Double>?
        var requestMS = 0, decodeMS = 0, bytesIn = 0
        if let preferred, let still = await preferred.image(at: request.time, read: readSheet) {
            image = still
            source = "sheet"
        } else if case .proxy = input, let prepared = await timelineImage(at: request.time) {
            (image, source, cue) = (prepared.0, "timeline", prepared.1)
        } else if case .proxy = input, let saved = await archive?.read(at: request.time) {
            (image, source, cue) = (saved.0, "saved", saved.1)
        } else {
            guard !closed, !Task.isCancelled,
                  let decoded = await sample(input, at: request.time, directory: directory, network: network, token: token, renew: renew) else { return nil }
            (image, source, cue, requestMS, decodeMS, bytesIn) = decoded
        }
        guard !closed, !Task.isCancelled,
              let bitmap = Self.bitmap(image, width: request.width, height: request.height,
                                       single: cue != nil) else { return nil }
        let url = directory.appendingPathComponent(UUID().uuidString + (cue == nil ? ".bgra" : ".still.bgra"))
        guard (try? bitmap.write(to: url, options: .atomic)) != nil else { return nil }
        let frame = Frame(url: url, bytes: bitmap.count, source: source, cue: cue,
                          requestMS: requestMS, decodeMS: decodeMS, bytesIn: bytesIn)
        // Keep the cache write off the interactive return path.
        if let archive, let cue, source != "saved" && source != "lite" && source != "timeline" {
            Task(priority: .utility) { await archive.save(image, at: request.time, cue: cue) }
        }
        // If a canceled reader completed late, never accumulate inaccessible
        // duplicates for the same key.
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

    func close() {
        closed = true
        if let builder { Task { await builder.close() } }
        builder = nil
        plan = nil
        order.removeAll()
        decoderExpiry?.cancel()
        decoderExpiry = nil
        decoder.close()
        indexedCount = 0
        archive = nil
        if let root { try? FileManager.default.removeItem(at: root) }
        root = nil
        cache.removeAll()
        recent.removeAll()
        sidecars.removeAll()
        retained = 0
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

    private func readSheet(_ raw: URLRequest, limit: Int) async -> Data? {
        guard !closed, !Task.isCancelled, let url = raw.url else { return nil }
        if let cached = sidecars.first(where: { $0.0 == url })?.1 { return cached.count <= limit ? cached : nil }
        let data: Data?
        if url.isFileURL {
            if let file = try? FileHandle(forReadingFrom: url) {
                defer { try? file.close() }
                data = try? file.read(upToCount: limit + 1)
            } else { data = nil }
        } else {
            var request = raw
            request.timeoutInterval = 1.5
            data = try? await SourceHTTP.data(request, maximumBytes: limit)
        }
        guard !closed, !Task.isCancelled, let data, data.count <= limit else { return nil }
        if data.count <= Self.heldSheetLimit {
            sidecars.append((url, data))
            while sidecars.reduce(0, { $0 + $1.1.count }) > Self.heldSheetLimit { sidecars.removeFirst() }
        }
        return data
    }

    // A held pointer produces one event. A busy slot must not leave the
    // timestamp there forever. Only retry explicit temporary refusals from
    // the helper. It never charges a media request for these responses.
    private func packet(_ url: URL, network: Bool, renew: Renew?) async -> (Data, HTTPURLResponse)? {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3.5)
        // Retry quickly around a frame slot becoming free. Keep the
        // deadline bounded even if the provider is cooling down.
        let deadline = ContinuousClock.now + .seconds(5)
        var delay = 35
        while !closed && !Task.isCancelled {
            guard let (data, result) = try? await Self.loopback.data(for: request),
                  !closed, !Task.isCancelled, let response = result as? HTTPURLResponse else { return nil }
            switch response.statusCode {
            case 200: return (data, response)
            case 202 where network:
                guard ContinuousClock.now < deadline else { return nil }
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return nil }
                delay = min(250, delay * 2)
            case 410 where network:
                guard let renew, lastRenewal.map({ $0.duration(to: .now) >= .seconds(45) }) ?? true else { return nil }
                lastRenewal = .now
                guard await renew() else { return nil }
            default: return nil
            }
        }
        return nil
    }

    private func sample(_ input: Input, at time: Double, directory: URL,
                        network: Bool, token: UUID?, renew: Renew?, preparing: Bool = false) async -> (CGImage, String, Range<Double>?, Int, Int, Int)? {
        switch input {
        case .none: return nil
        case .file(let local):
            guard ["avi", "m4v", "mkv", "mov", "mp4", "mpeg", "mpg", "ts", "m2ts", "webm"]
                .contains(local.pathExtension.lowercased()),
                  let frame = SceneFrameDecoder.image(file: local, at: time) else { return nil }
            return (frame, "disk", nil, 0, 0, 0)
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
            parts.query = nil
            guard let url = parts.url else { return nil }
            let began = ProcessInfo.processInfo.systemUptime
            guard let (data, response) = await packet(url, network: network && !preparing, renew: renew),
                  let source = response.value(forHTTPHeaderField: "X-Fastio-Preview"),
                  source == "cache" || source == "network" || (liveToken != nil && source == "lite"),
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
            guard let frame = decoder.load(packet: data, in: directory) else {
                guard !preparing, source == "lite", !Task.isCancelled else { return nil }
                failedRendition = liveToken
                return await sample(input, at: time, directory: directory, network: network, token: nil, renew: renew)
            }
            let cue = Self.cueRange(start: response.value(forHTTPHeaderField: "X-Fastio-Cue-Start"),
                                    end: response.value(forHTTPHeaderField: "X-Fastio-Cue-End"), time: time)
            return (frame, source, cue, Int((received - began) * 1000),
                    Int((ProcessInfo.processInfo.systemUptime - received) * 1000), data.count)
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
