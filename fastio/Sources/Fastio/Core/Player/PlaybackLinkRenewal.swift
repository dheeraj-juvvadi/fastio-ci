import Foundation

// Proactive link renewal and measured server recovery for a playing TorBox
// file. TorBox links last about 3 h; the embedded player used to keep reading
// a dead link until mpv gave up. The renewer mints the SAME torrent file with
// the SAME account again, checks the profile and account before minting and
// again before handing the link to nvp, and never touches any other link.
//
// Quiet by design: no player text, no state change on the player. The only
// network it spends is the TorBox mint itself (one per ~2 h 15 m, plus at most
// one extra mint when the answer measured slow). Measured server switches
// have a separate allowance. Health samples come from the local daemon.

/// Why a renewal runs.
enum LinkRenewalReason: String, Sendable, Equatable {
    /// The link is old but still valid: renew gently, bodies keep streaming.
    case expiring
    /// The daemon saw an expiry status (401/403/404/410) on this link.
    case expired
    /// Measured: this server cannot carry the stream and the buffer is draining.
    case degraded
    /// The server stopped answering (origin_down, not a placeholder).
    case outage

    var avoidsCurrentHost: Bool { self == .degraded || self == .outage }
    var keepsStreamingBodies: Bool { self == .expiring }
    /// A dead or failing link is needed even while the viewer seeks.
    var urgent: Bool { self != .expiring && self != .degraded }
}

/// What the player is doing, as the owning session reports it.
struct LinkRenewalActivity: Equatable, Sendable {
    /// First frame shown, not switching sources, no terminal failure.
    var ready = false
    var paused = false
    var seeking = false
    var buffering = false

    var playing: Bool { ready && !paused && !seeking }
}

/// Timing, backoff and churn limits. Pure, so tests drive it with a fake clock.
struct LinkRenewalPolicy: Sendable, Equatable {
    /// Same threshold as nvp's `link::REFRESH_AGE` and DebridLinkCache reuse.
    static let renewAge: TimeInterval = 2 * 3600 + 15 * 60
    static let minGap: TimeInterval = 45
    static let fastDegradedGap: TimeInterval = 10
    static let maxBackoff: TimeInterval = 300
    /// Two measured switches in a burst, then one back per clean ten minutes.
    static let maxHostSwitches = 2
    static let switchRecoveryInterval: TimeInterval = 10 * 60

    private(set) var lastAttempt: Date?
    private(set) var failures = 0
    private(set) var blockedUntil = Date.distantPast
    private(set) var hostSwitches = 0
    private(set) var fastDegradedUsed = false
    private var lastFailure: Date?
    private var attempted: LinkRenewalReason?
    private var urgentFailures = 0
    private var cleanSince: TimeInterval?

    static func ageDue(mintedAt: Date, now: Date) -> Bool {
        now.timeIntervalSince(mintedAt) >= renewAge
    }

    /// Proactive maintenance keeps the original quiet schedule.
    var gap: TimeInterval {
        failures == 0 ? Self.minGap : min(Self.maxBackoff, Self.minGap * pow(2, Double(failures)))
    }

    func nextAttempt(for reason: LinkRenewalReason) -> Date {
        guard let lastAttempt else { return blockedUntil }
        let earliest = reason.urgent
            ? max(lastAttempt, lastFailure ?? .distantPast).addingTimeInterval(TransientBackoff.delay(after: urgentFailures))
            : lastAttempt.addingTimeInterval(gap)
        return max(blockedUntil, earliest)
    }

    func allows(_ reason: LinkRenewalReason, now: Date) -> Bool {
        guard now >= nextAttempt(for: reason) else { return false }
        return !reason.avoidsCurrentHost || hostSwitches < Self.maxHostSwitches
    }

    /// Only a new severe measurement can take this path. Never bypass a
    /// provider deadline, failed-attempt backoff, or the overall switch cap.
    func allowsFastDegraded(now: Date) -> Bool {
        guard !fastDegradedUsed, hostSwitches < Self.maxHostSwitches,
              now >= blockedUntil else { return false }
        let delay = failures == 0 ? Self.fastDegradedGap : gap
        return lastAttempt.map { now.timeIntervalSince($0) >= delay } ?? true
    }

    mutating func block(now: Date, for seconds: TimeInterval) {
        guard seconds.isFinite, seconds > 0 else { return }
        blockedUntil = max(blockedUntil, now.addingTimeInterval(seconds))
        cleanSince = nil
    }

    /// File-specific retry history can be discarded on an upgrade, but
    /// changing the file must not buy another fast attempt or lift a 429.
    mutating func changedFile() {
        let until = blockedUntil, used = fastDegradedUsed
        self = Self()
        blockedUntil = until
        fastDegradedUsed = used
    }

    /// Uptime excludes time the Mac spends asleep. Pause, seek, buffering,
    /// and another unhealthy observation interrupt the clean interval.
    mutating func observePlayback(clean: Bool, at uptime: TimeInterval) {
        guard clean, hostSwitches > 0 || fastDegradedUsed else { cleanSince = nil; return }
        guard let cleanSince, uptime >= cleanSince else { self.cleanSince = uptime; return }
        if uptime - cleanSince >= Self.switchRecoveryInterval {
            hostSwitches = max(0, hostSwitches - 1)
            fastDegradedUsed = false
            self.cleanSince = hostSwitches == 0 ? nil : uptime
        }
    }

    mutating func began(_ reason: LinkRenewalReason, now: Date, fastDegraded: Bool = false) {
        lastAttempt = now
        attempted = reason
        if reason != .expiring { cleanSince = nil }
        if reason.avoidsCurrentHost { hostSwitches += 1 }
        // Charge an attempt even if the answer is the old host or the
        // provider refuses it. An error must never buy a second fast mint.
        if reason == .degraded && fastDegraded { fastDegradedUsed = true }
    }

    mutating func succeeded() {
        attempted = nil
        lastFailure = nil
        failures = 0
        urgentFailures = 0
    }

    mutating func cancelAttempt() {
        if attempted?.avoidsCurrentHost == true { hostSwitches -= 1 }
        attempted = nil
    }

    mutating func failed(now: Date, retryAfter: TimeInterval? = nil, sameServer: Bool = false) {
        // A provider or IPC failure never made a switch. A repeated answer
        // on the same host does count, to bound futile re-minting.
        if attempted?.avoidsCurrentHost == true, !sameServer { hostSwitches -= 1 }
        if attempted?.urgent == true { urgentFailures = min(urgentFailures + 1, 4) }
        attempted = nil
        lastFailure = now
        failures = min(failures + 1, 8)
        if let retryAfter { block(now: now, for: retryAfter) }
    }
}

/// The passive meter reports the interval *ending* at each sample. Two
/// consecutive 5 s intervals below 45% therefore represent ten slow seconds.
/// A short response is distinct from a seek cancellation or a 4xx/5xx.
struct SevereEdgeDetector {
    private static let dropWindow: TimeInterval = 30
    private var previous: (at: TimeInterval, early: Int64?)?
    private var activeSince: TimeInterval = 0
    private var slowSince: TimeInterval?
    private var drops: [TimeInterval] = []

    var impaired: Bool { slowSince != nil || !drops.isEmpty }

    mutating func observe(mbps: Double?, bitrateMbps: Double?, endedEarly: Int64?, now: TimeInterval) -> Bool {
        defer { previous = (now, endedEarly) }
        guard let last = previous, now > last.at, now - last.at <= Self.dropWindow,
              (endedEarly ?? 0) >= (last.early ?? 0) else {
            activeSince = now
            slowSince = nil
            drops.removeAll()
            return false
        }
        if let mbps, let bitrateMbps, bitrateMbps > 0, mbps < 0.45 * bitrateMbps {
            slowSince = slowSince ?? last.at
        } else {
            slowSince = nil
        }
        drops.removeAll { now - $0 > Self.dropWindow }
        if let endedEarly, let baseline = last.early, endedEarly > baseline {
            if endedEarly - baseline >= 2 { drops = [now, now] }
            else { drops = [drops.last, now].compactMap { $0 } }
        }
        guard now - activeSince >= LinkRenewalPolicy.fastDegradedGap else { return false }
        return drops.count >= 2 || slowSince.map { now - $0 >= LinkRenewalPolicy.fastDegradedGap } == true
    }
}

/// The file a session plays and the account and profile it belongs to.
struct LinkRenewalTarget: Sendable, Equatable {
    /// The daemon cache key (compared case-insensitively; nvp lowercases it).
    var cacheKey: String
    let torrentID: String
    let fileID: Int?
    /// `DownloadItem.identity(for: torboxKey)` of the key that minted the link.
    let account: String
    let profile: UUID?
    /// DebridLinkCache key, so the next play of this file reuses the fresh link.
    let resolveKey: String?
    let playbackKey: String
    /// The provider's size of the file, stored with each renewed link.
    var sizeBytes: Int64? = nil

    /// Only TorBox media links with a known torrent file qualify. Anything
    /// else (addon redirects, other providers, local files) is never renewed.
    static func make(identity: PlaybackIdentity, cacheKey: String, url: URL, profile: UUID?,
                     resolveKey: String? = nil, sizeBytes: Int64? = nil) -> LinkRenewalTarget? {
        guard let file = identity.cloudCaptions, !file.torrentID.isEmpty, !file.account.isEmpty,
              !cacheKey.isEmpty, url.scheme == "https" || url.scheme == "http",
              CDNRegion.isTorBoxMediaHost(url.host) else { return nil }
        return LinkRenewalTarget(cacheKey: cacheKey, torrentID: file.torrentID, fileID: file.videoID,
                                 account: file.account, profile: profile, resolveKey: resolveKey,
                                 playbackKey: identity.key, sizeBytes: sizeBytes.flatMap { $0 > 0 ? $0 : nil })
    }

    /// For sessions that hold the torrent file and key directly.
    static func make(torrentID: String?, fileID: Int?, torboxKey: String, providerID: String,
                     cacheKey: String, url: URL, profile: UUID?, playbackKey: String,
                     resolveKey: String? = nil, sizeBytes: Int64? = nil) -> LinkRenewalTarget? {
        guard providerID.lowercased() == "torbox", let torrentID, !torrentID.isEmpty, !cacheKey.isEmpty,
              let account = DownloadItem.identity(for: torboxKey),
              url.scheme == "https" || url.scheme == "http", CDNRegion.isTorBoxMediaHost(url.host) else { return nil }
        return LinkRenewalTarget(cacheKey: cacheKey, torrentID: torrentID, fileID: fileID, account: account,
                                 profile: profile, resolveKey: resolveKey, playbackKey: playbackKey,
                                 sizeBytes: sizeBytes.flatMap { $0 > 0 ? $0 : nil })
    }
}

/// Outcome of the most recent renewal attempt (hosts never; links never).
enum LinkRenewalOutcome: Equatable, Sendable {
    case renewed(LinkRenewalReason)
    case sameServer(LinkRenewalReason)
    case refused(LinkRenewalReason)
    case failed(LinkRenewalReason)
    case disabled
}

/// Everything the renewer touches outside itself. `live` is production; tests
/// pass fakes and never reach TorBox or the daemon.
struct LinkRenewalEnvironment {
    /// Mint the same torrent file again. `avoidHost` makes the client skip a
    /// cached answer on that host.
    var mint: @Sendable (_ torrentID: String, _ fileID: Int?, _ avoidHost: String?) async throws -> URL
    /// Account fingerprint of the TorBox key the user has NOW (nil: none, or not TorBox).
    var currentAccount: @MainActor () -> String?
    var currentProfile: @MainActor () -> UUID?
    /// Gentle renewal (bodies on the old link keep streaming).
    var renew: @Sendable (_ key: String, _ url: String) async -> Bool
    /// Full swap (used when the current link or server is failing).
    var swap: @Sendable (_ key: String, _ url: String) async -> Bool
    var remember: @Sendable (_ target: LinkRenewalTarget, _ url: URL, _ mintedAt: Date) async -> Void
    var stats: @Sendable () async -> NvpOriginHealth?
    var events: @Sendable () async -> AsyncStream<NvpDaemonEvent>
    var now: @Sendable () -> Date = { Date() }
    var uptime: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var sleep: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    /// New daemons report interrupted bodies and 429 counters in the same
    /// stats reply. Existing health-only environments remain usable.
    var linkSample: (@Sendable () async -> NvpLinkSample?)? = nil
    var cooldown: @Sendable (URL) async -> TimeInterval = { _ in 0 }

    /// Downloads can observe a CDN 429 independently of nvp. Consult their
    /// shared host deadline as well as Swift's API and media rate limiter.
    private static func sharedCooldown(for media: URL) async -> TimeInterval {
        let api = await RateLimiter.shared.blockedFor(host: TorBoxClient.defaultBaseURL.host ?? "api.torbox.app")
        guard let host = CDNRegion.normalized(media.host) else { return api }
        let cdn = await RateLimiter.shared.blockedFor(host: host)
        let transfers = MediaCooldown.hostKey(media).map {
            MediaCooldown.remaining(in: MediaConnectionSlot.sharedDirectory, key: $0)
        } ?? 0
        return max(api, cdn, transfers)
    }

    /// Production wiring: TorBox for the mint (forced, so a cached answer on a
    /// dying host is never reused), nvp for the swap, DebridLinkCache to remember.
    /// `account` pins the mint to the account that minted the playing link: a
    /// key that belongs to anyone else is never used, even for a moment.
    @MainActor
    static func live(account: String? = nil) -> LinkRenewalEnvironment {
        LinkRenewalEnvironment(
            mint: { torrentID, fileID, avoidHost in
                let key = await MainActor.run { Settings.shared.debrid.torboxAPIKey }
                guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw DebridError.torboxKeyRemoved }
                if let account, DownloadItem.identity(for: key) != account { throw DebridError.torboxKeyRemoved }
                try Task.checkCancellation()
                return try await TorBoxClient(apiKey: key).requestDownloadURL(
                    torrentID: torrentID, fileID: fileID, failedHost: avoidHost, forceRefresh: true)
            },
            currentAccount: {
                guard Settings.shared.debrid.providerID.lowercased() == "torbox" else { return nil }
                return DownloadItem.identity(for: Settings.shared.debrid.torboxAPIKey)
            },
            currentProfile: { Settings.shared.activeProfileID },
            renew: { key, url in await NvpDaemonClient.shared.renewURL(key: key, url: url) },
            swap: { key, url in await NvpDaemonClient.shared.swapURL(key: key, url: url) },
            remember: { target, url, mintedAt in
                guard let resolveKey = target.resolveKey else { return }
                await DebridLinkCache.shared.storeRenewed(DebridLinkEntry(torrentID: target.torrentID,
                    fileID: target.fileID, url: url.absoluteString, mintedAt: mintedAt,
                    playbackKey: target.playbackKey, sizeBytes: target.sizeBytes), for: resolveKey)
            },
            stats: { await NvpDaemonClient.shared.playbackStats().health },
            events: { await NvpDaemonClient.shared.eventStream() },
            linkSample: { await NvpDaemonClient.shared.linkSample() },
            cooldown: { await sharedCooldown(for: $0) })
    }

    /// When the link in use was minted, or nil when nothing dates this exact
    /// link. A cached start link can already be up to 2 h 15 m old, and
    /// DebridLinkCache can date a link by when it was stored rather than when
    /// TorBox minted it (a non-forced resolve may return a link from
    /// ResponseCache). The TorBox response cache stores the real mint time,
    /// so the earliest date that matches this exact URL wins.
    static func mintedAt(of url: URL, playbackKey: String, torboxKey: String,
                         resolveKey: String? = nil, torrentID: String? = nil, fileID: Int? = nil) async -> Date? {
        await mintedAt(of: url, playbackKey: playbackKey, cacheAccount: DebridResolveKey.account(torboxKey),
                       resolveKey: resolveKey, torrentID: torrentID, fileID: fileID)
    }

    /// `cacheAccount` is `DebridResolveKey.account(key)` of the key that minted the link.
    static func mintedAt(of url: URL, playbackKey: String, cacheAccount account: String,
                         resolveKey: String? = nil, torrentID: String? = nil, fileID: Int? = nil) async -> Date? {
        var dates: [Date] = []
        if let resolveKey, let entry = await DebridLinkCache.shared.entry(for: resolveKey),
           entry.url == url.absoluteString { dates.append(entry.mintedAt) }
        if let entry = await DebridLinkCache.shared.entry(forPlaybackKey: playbackKey, account: account),
           entry.url == url.absoluteString { dates.append(entry.mintedAt) }
        if let torrentID, let key = torboxResponseKey(account: account, torrentID: torrentID, fileID: fileID),
           let cached = await ResponseCache.shared.lookup(key),
           String(data: cached.data, encoding: .utf8) == url.absoluteString { dates.append(cached.fetchedAt) }
        return earliestMint(dates)
    }

    /// Pure: the oldest candidate date (a younger guess renews too late).
    static func earliestMint(_ dates: [Date]) -> Date? { dates.min() }

    /// Same key TorBoxClient.requestDownloadURL caches its answer under.
    static func torboxResponseKey(account: String, torrentID: String, fileID: Int?,
                                  base: URL = TorBoxClient.defaultBaseURL) -> String? {
        guard !account.isEmpty, !torrentID.isEmpty else { return nil }
        return "torbox:requestdl:\(account):\(base.absoluteString):\(torrentID):\(fileID.map(String.init) ?? "all")"
    }
}

@MainActor
final class PlaybackLinkRenewer {
    weak var playbackSpeed: PlaybackSpeedSession?
    /// How often a playing session samples the daemon's counters (local IPC).
    static let sampleInterval: TimeInterval = 5

    private(set) var target: LinkRenewalTarget
    private var url: URL
    private(set) var mintedAt: Date
    private(set) var activity = LinkRenewalActivity()
    private(set) var policy = LinkRenewalPolicy()
    private(set) var pending: LinkRenewalReason?
    private(set) var lastOutcome: LinkRenewalOutcome?
    private(set) var renewals = 0
    private(set) var mints = 0
    /// Embedded sessions let the renewer handle outages; the daemon session
    /// keeps its own recovery for them.
    let handlesOutage: Bool
    /// Told about each link the renewer installed (sessions keep their URL in step).
    var onRenewed: (@MainActor (URL) -> Void)?

    private let environment: LinkRenewalEnvironment
    private let measurements: CDNHostMeasurements
    private var meter = CDNThroughputMeter()
    private var detector = CDNDegradationDetector()
    private var severe = SevereEdgeDetector()
    private var last429: Int64?
    private var lastCooldownUS: Int64?
    private var bitrateMbps: Double?
    private var task: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var eventsTask: Task<Void, Never>?
    private var clockTask: Task<Void, Never>?
    private var generation = 0
    private var stopped = false
    private var disabled = false

    init(target: LinkRenewalTarget, url: URL, mintedAt: Date, handlesOutage: Bool = true,
         environment: LinkRenewalEnvironment, measurements: CDNHostMeasurements? = nil) {
        self.target = target
        self.url = url
        self.mintedAt = mintedAt
        self.handlesOutage = handlesOutage
        self.environment = environment
        self.measurements = measurements ?? .shared
    }

    var currentHost: String? { CDNRegion.normalized(url.host) }
    var renewing: Bool { task != nil }

    // MARK: Lifecycle

    /// Starts listening for daemon events and the slow sampling clock.
    /// `ownEvents: false` when the owner already forwards events via `handle`.
    func start(ownEvents: Bool = true) {
        guard !stopped, clockTask == nil else { return }
        if ownEvents {
            let environment = environment
            eventsTask = Task { [weak self] in
                let events = await environment.events()
                for await event in events {
                    guard !Task.isCancelled, let self, !self.stopped else { return }
                    self.handle(event)
                }
            }
        }
        startClock()
    }

    /// Baseline the counters at first frame, not five seconds later.
    private func startClock() {
        clockTask?.cancel()
        let sleep = environment.sleep
        clockTask = Task { [weak self] in
            while !Task.isCancelled, self?.stopped == false {
                await self?.tick()
                do { try await sleep(Self.sampleInterval) } catch { return }
            }
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        generation &+= 1
        task?.cancel(); task = nil
        retryTask?.cancel(); retryTask = nil
        eventsTask?.cancel(); eventsTask = nil
        clockTask?.cancel(); clockTask = nil
        pending = nil
    }

    /// The owner took over the link (a full recovery): drop any renewal in
    /// flight so its answer is never installed over the owner's. What is
    /// pending stays, and waits until the owner reports ready again.
    func cancelInFlight() {
        retryTask?.cancel(); retryTask = nil
        guard task != nil else { return }
        generation &+= 1
        task?.cancel(); task = nil
        policy.cancelAttempt()
    }

    /// The session switched to another file (quick-start upgrade) or the
    /// owner re-resolved the link itself: follow it, or stop if it no longer
    /// qualifies. An in-flight renewal for the old link is dropped.
    func adopt(target newTarget: LinkRenewalTarget?, url newURL: URL, mintedAt newMintedAt: Date) {
        generation &+= 1
        task?.cancel(); task = nil
        retryTask?.cancel(); retryTask = nil
        policy.cancelAttempt()
        guard let newTarget, CDNRegion.isTorBoxMediaHost(newURL.host) else { stop(); return }
        if newTarget.torrentID != target.torrentID || newTarget.fileID != target.fileID {
            policy.changedFile()
        }
        target = newTarget
        url = newURL
        mintedAt = newMintedAt
        pending = nil
        resetMeasurements()
        bitrateMbps = nil
        last429 = nil
        lastCooldownUS = nil
    }

    // MARK: Inputs

    func update(_ next: LinkRenewalActivity) {
        guard next != activity else { return }
        let wasPlaying = activity.playing
        activity = next
        observePlayback()
        if !next.playing {
            resetMeasurements()
            if pending == .degraded { pending = nil }
        }
        if next.playing, !wasPlaying {
            if clockTask != nil { startClock() }
            evaluate()
        } else if pending?.urgent == true { evaluate() }
    }

    func handle(_ event: NvpDaemonEvent) {
        guard !stopped, !disabled, sameKey(event.key) else { return }
        if let reason = event.reason?.lowercased(),
           reason.contains("429") || reason.contains("throttl") || reason.contains("cooldown") {
            blockForPressure(RateLimiter.torboxRateLimit)
            return
        }
        switch event.kind {
        case .linkExpiring:
            request(event.reason == "status" ? .expired : .expiring)
        case .originDown:
            guard handlesOutage, ProviderSourceIssue(reason: event.reason) != .placeholder else { return }
            request(.outage)
        default: break
        }
    }

    private func resetMeasurements() {
        meter.reset()
        detector.clearWindows()
        severe = SevereEdgeDetector()
    }

    private func blockForPressure(_ seconds: TimeInterval) {
        policy.block(now: environment.now(), for: seconds)
        if pending == .degraded { pending = nil }
        resetMeasurements()
    }

    /// Counters are cumulative. A 429 from a previous file is not an active
    /// throttle. A new one without an advertised wait gets the TorBox default.
    private func providerWait(_ health: NvpOriginHealth, counters: NvpLinkSample?) -> TimeInterval {
        let wait = max(health.throttleSeconds ?? 0, health.budgetWaitSeconds ?? 0)
        guard let counters else { return wait }
        defer { last429 = counters.status429; lastCooldownUS = counters.cooldownWaitUS }
        if let previous = last429, let count = counters.status429, count > previous,
           (health.throttleSeconds ?? 0) <= 0 {
            return max(wait, RateLimiter.torboxRateLimit)
        }
        if let previous = lastCooldownUS, let elapsed = counters.cooldownWaitUS, elapsed > previous {
            return max(wait, Self.sampleInterval)
        }
        return wait
    }

    func observe(_ sample: NvpLinkSample, now: TimeInterval) {
        observe(sample.health, counters: sample, now: now)
    }

    func observe(_ health: NvpOriginHealth, now: TimeInterval) {
        observe(health, counters: nil, now: now)
    }

    private func observe(_ health: NvpOriginHealth, counters: NvpLinkSample?, now: TimeInterval) {
        guard !stopped, !disabled, sameKey(health.key) else { return }
        let active = activity.playing && !renewing
        let wait = providerWait(health, counters: counters)
        if wait > 0 { blockForPressure(wait) }
        let excused = !active || environment.now() < policy.blockedUntil || health.down
        let mbps = meter.observe(bytes: health.fetchedBytes, connections: health.connections,
                                 aheadSeconds: health.aheadSeconds, targetAheadSeconds: health.targetAheadSeconds,
                                 at: now, active: !excused)
        if let bitrate = health.bitrateBps, bitrate > 0 { bitrateMbps = bitrate / 1_000_000 }
        if let mbps { measurements.record(host: currentHost, mbps: mbps) }
        if active, let key = health.key, key.lowercased() == target.cacheKey.lowercased() {
            playbackSpeed?.observe(health, mbps: mbps, host: currentHost)
        }
        guard !excused else {
            resetMeasurements()
            policy.observePlayback(clean: false, at: now)
            return
        }
        // Unknown pressure is never enough evidence to accelerate a mint.
        // Legacy helpers can still use the ordinary three-window detector.
        let confirmedClean = health.key != nil && health.budgetWaitSeconds == 0 && health.throttleSeconds == 0
        if !confirmedClean { severe = SevereEdgeDetector() }
        let failing = confirmedClean && severe.observe(mbps: mbps, bitrateMbps: bitrateMbps,
                                                        endedEarly: counters?.endedEarly, now: now)
        if severe.impaired { policy.observePlayback(clean: false, at: now) }
        let ordinary = detector.observe(mbps: mbps, bitrateMbps: bitrateMbps, aheadSeconds: health.aheadSeconds,
                                        now: now, excused: false)
        let fast = failing && policy.allowsFastDegraded(now: environment.now())
        if fast || ordinary {
            request(.degraded, fastDegraded: fast)
        }
    }

    /// Clock: sample while playing, then check whether the link is due.
    func tick() async {
        guard !stopped, !disabled else { return }
        if activity.playing, !renewing {
            let generation = generation
            if let read = environment.linkSample {
                let sample = await read()
                guard !Task.isCancelled, !stopped, generation == self.generation else { return }
                if let sample { observe(sample, now: environment.uptime()) }
                else { resetMeasurements(); policy.observePlayback(clean: false, at: environment.uptime()) }
            } else if let health = await environment.stats(), !Task.isCancelled, !stopped, generation == self.generation {
                observe(health, now: environment.uptime())
            }
        }
        evaluate()
    }

    // MARK: Decisions

    private func sameKey(_ key: String?) -> Bool {
        key == nil || key?.lowercased() == target.cacheKey.lowercased()
    }

    private func rank(_ reason: LinkRenewalReason) -> Int {
        switch reason {
        case .expired: 3
        case .outage: 2
        case .degraded: 1
        case .expiring: 0
        }
    }

    private func request(_ reason: LinkRenewalReason, fastDegraded: Bool = false) {
        if reason != .expiring {
            observePlayback()
            policy.observePlayback(clean: false, at: environment.uptime())
        }
        if pending.map({ rank($0) < rank(reason) }) ?? true { pending = reason }
        evaluate(fastDegraded: fastDegraded)
    }

    private func observePlayback() {
        let clean = activity.playing && !activity.buffering && !renewing && pending == nil
            && !severe.impaired && environment.now() >= policy.blockedUntil
        policy.observePlayback(clean: clean, at: environment.uptime())
    }

    func evaluate() {
        evaluate(fastDegraded: false)
    }

    private func evaluate(fastDegraded: Bool) {
        guard !stopped, !disabled, task == nil else { return }
        observePlayback()
        if pending == nil, LinkRenewalPolicy.ageDue(mintedAt: mintedAt, now: environment.now()) { pending = .expiring }
        guard let reason = pending else { return }
        // Expiring and degraded wait for clean playback (no renewal during a
        // seek or pause). A dead link is needed even mid-seek, never while paused.
        let eligible = reason.urgent ? activity.ready && !activity.paused : activity.playing
        guard eligible else {
            retryTask?.cancel(); retryTask = nil
            return
        }
        let now = environment.now()
        let fast = fastDegraded && reason == .degraded && policy.allowsFastDegraded(now: now)
        guard fast || policy.allows(reason, now: now) else {
            // Out of measured switches: drop the wish instead of retrying forever.
            if reason.avoidsCurrentHost, policy.hostSwitches >= LinkRenewalPolicy.maxHostSwitches {
                pending = nil
            } else if reason.urgent {
                scheduleRetry(for: reason, now: now)
            }
            return
        }
        guard sessionMatches() else { return }
        retryTask?.cancel(); retryTask = nil
        policy.began(reason, now: now, fastDegraded: fast)
        generation &+= 1
        let generation = generation
        let avoid = reason.avoidsCurrentHost ? currentHost : nil
        task = Task { [weak self] in await self?.perform(reason, avoid: avoid, generation: generation) }
    }

    /// A one-shot wakeup lets a dead link retry before the next 5 s stats tick.
    private func scheduleRetry(for reason: LinkRenewalReason, now: Date) {
        guard retryTask == nil else { return }
        let delay = policy.nextAttempt(for: reason).timeIntervalSince(now)
        guard delay > 0 else { return }
        let sleep = environment.sleep
        retryTask = Task { [weak self] in
            do { try await sleep(delay) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.retryTask = nil
            self.evaluate()
        }
    }

    private func sessionMatches() -> Bool {
        environment.currentProfile() == target.profile && environment.currentAccount() == target.account
    }

    private func current(_ generation: Int) -> Bool {
        !stopped && !Task.isCancelled && generation == self.generation && sessionMatches()
    }

    private func mintOnce(_ reason: LinkRenewalReason, avoid: String?, generation: Int) async throws -> URL {
        // A throttle can arrive after the measurement, or while a prior
        // answer was in flight. Recheck locally before every provider call.
        let blocked = await environment.cooldown(url)
        guard current(generation) else { throw CancellationError() }
        if blocked > 0 { throw DebridError.rateLimited(retryAfter: blocked) }
        if let read = environment.linkSample {
            guard let sample = await read(), let key = sample.health.key, sameKey(key) else {
                throw DebridError.emptyResponse
            }
            guard current(generation) else { throw CancellationError() }
            let wait = providerWait(sample.health, counters: sample)
            if wait > 0 { throw DebridError.rateLimited(retryAfter: wait) }
            if reason == .degraded,
               sample.health.down || (policy.fastDegradedUsed &&
                (sample.health.budgetWaitSeconds == nil || sample.health.throttleSeconds == nil)) {
                throw DebridError.emptyResponse
            }
        }
        guard current(generation), environment.now() >= policy.blockedUntil,
              reason.urgent ? activity.ready && !activity.paused : activity.playing else {
            throw CancellationError()
        }
        mints += 1
        let fresh = try await environment.mint(target.torrentID, target.fileID, avoid)
        guard fresh.scheme == "https" || fresh.scheme == "http", CDNRegion.isTorBoxMediaHost(fresh.host) else {
            throw DebridError.unexpectedShape("renewal returned a non-media link")
        }
        return fresh
    }

    private func perform(_ reason: LinkRenewalReason, avoid: String?, generation: Int) async {
        defer {
            if generation == self.generation {
                task = nil
                // Cancellation or a profile change can end the mint before
                // a success or failure consumes the reservation.
                policy.cancelAttempt()
                observePlayback()
                if let pending, pending.urgent, activity.ready, !activity.paused {
                    scheduleRetry(for: pending, now: environment.now())
                }
            }
        }
        do {
            // The link's clock starts when its mint was REQUESTED: the earliest
            // moment TorBox can have minted it. Dating it from the install would
            // make the next renewal late by the mint and swap time.
            var requestedAt = environment.now()
            var fresh = try await mintOnce(reason, avoid: avoid, generation: generation)
            guard current(generation) else { return }
            let host = CDNRegion.normalized(fresh.host)
            let measuredOK = CDNHostChoice.accept(fresh: host, current: currentHost,
                                                  bitrateMbps: bitrateMbps, measurements: measurements)
            if reason == .degraded, host == avoid {
                // The provider decides placement. Never chase the same edge
                // with another requestdl when playback is merely degraded.
                finish(.sameServer(reason), ok: false)
                return
            }
            if reason == .degraded, !measuredOK {
                finish(.refused(reason), ok: false)
                return
            }
            if (avoid != nil && host == avoid) || !measuredOK {
                // One more mint, steering away from the server just judged.
                requestedAt = environment.now()
                fresh = try await mintOnce(reason, avoid: host, generation: generation)
                guard current(generation) else { return }
            }
            if let avoid, CDNRegion.normalized(fresh.host) == avoid {
                finish(.sameServer(reason), ok: false)
                return
            }
            let key = target.cacheKey
            let installed = reason.keepsStreamingBodies
                ? await environment.renew(key, fresh.absoluteString)
                : await environment.swap(key, fresh.absoluteString)
            guard !stopped, generation == self.generation else { return }
            guard installed else { finish(.refused(reason), ok: false); return }
            url = fresh
            mintedAt = requestedAt
            renewals += 1
            resetMeasurements()
            finish(.renewed(reason), ok: true)
            onRenewed?(fresh)
            let target = target, minted = mintedAt
            await environment.remember(target, fresh, minted)
        } catch is CancellationError {
            return
        } catch DebridError.rateLimited(let wait) {
            guard generation == self.generation else { return }
            let delay = wait.isFinite && wait > 0 ? wait : RateLimiter.torboxRateLimit
            blockForPressure(delay)
            policy.failed(now: environment.now())
            lastOutcome = .failed(reason)
        } catch DebridError.torboxKeyRemoved {
            guard generation == self.generation else { return }
            disable()
        } catch {
            guard generation == self.generation else { return }
            finish(.failed(reason), ok: false)
        }
    }

    private func finish(_ outcome: LinkRenewalOutcome, ok: Bool) {
        lastOutcome = outcome
        if ok {
            policy.succeeded()
            pending = nil
        } else {
            if case .sameServer(let reason) = outcome {
                policy.failed(now: environment.now(), sameServer: true)
                if pending == reason { pending = nil }
            } else {
                policy.failed(now: environment.now())
                // A fresh measurement must justify another proactive switch.
                // Outages and expired links stay pending across transient errors.
                if pending == .degraded { pending = nil }
            }
        }
    }

    private func disable() {
        disabled = true
        pending = nil
        lastOutcome = .disabled
    }
}
