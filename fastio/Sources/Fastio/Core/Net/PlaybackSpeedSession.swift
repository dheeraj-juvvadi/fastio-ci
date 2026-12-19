import Foundation

/// Owned only by a real, proxied player session. It follows player state
/// changes and uses the renewer's passive meter whenever one is attached.
@MainActor
final class PlaybackSpeedSession {
    private let profileID: UUID
    private let currentProfile: @MainActor () -> UUID?
    private let uptime: @MainActor () -> TimeInterval
    private let started: TimeInterval
    private let localStats: @Sendable (String) async -> NvpOriginHealth?
    private let events: AsyncStream<PlaybackSpeedUpdate>.Continuation
    private let writer: Task<Void, Never>
    private var activity = LinkRenewalActivity()
    private weak var source: PlaybackLinkRenewer?
    private var meter = CDNThroughputMeter()
    private var poll: Task<Void, Never>?
    private var lastPoll = -Double.infinity
    private var previousServer: PlaybackSpeedServer?
    private var previousFile: Int?
    private var startup: TimeInterval?
    private var stalls = 0
    private var finished = false

    init?(profileID: UUID?, history: PlaybackSpeedHistory = .shared, startedAt: Date = Date(),
          currentProfile: @escaping @MainActor () -> UUID? = { Settings.shared.activeProfileID },
          uptime: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
          localStats: @escaping @Sendable (String) async -> NvpOriginHealth? = {
              await NvpDaemonClient.shared.passivePlaybackHealth(key: $0)
          }) {
        guard let profileID, profileID == currentProfile() else { return nil }
        self.profileID = profileID
        self.currentProfile = currentProfile
        self.uptime = uptime
        self.localStats = localStats
        started = uptime()
        let (stream, continuation) = AsyncStream.makeStream(
            of: PlaybackSpeedUpdate.self, bufferingPolicy: .bufferingNewest(64))
        events = continuation
        writer = Task {
            await history.capture(profileID: profileID, startedAt: startedAt, events: stream)
        }
    }

    deinit { events.finish() }

    @discardableResult
    func finish() -> Task<Void, Never> {
        if !finished {
            finished = true
            source?.playbackSpeed = nil
            cancelPoll()
            events.finish()
        }
        return writer
    }

    private var isCurrent: Bool {
        guard !finished else { return false }
        guard profileID == currentProfile() else {
            finish()
            return false
        }
        return true
    }

    func update(_ next: LinkRenewalActivity, renewer: PlaybackLinkRenewer?) {
        guard !finished, next != activity || source !== renewer else { return }
        guard isCurrent else { return }
        if source !== renewer {
            source?.playbackSpeed = nil
            source = renewer
            renewer?.playbackSpeed = self
            cancelPoll()
        }
        let previous = activity
        activity = next
        if !next.playing { cancelPoll() }
        // The initial cache fill, seek restarts and resuming while still
        // waiting for cache are not fresh playback stalls.
        let stalled = previous.playing && !previous.buffering && next.playing && next.buffering
        let firstFrame = startup == nil && next.ready
        if firstFrame { startup = max(0, uptime() - started) }
        if stalled { stalls += 1 }
        if firstFrame || stalled || previous.playing != next.playing { emit() }
    }

    /// Called only after the renewer checks the active daemon key.
    func observe(_ health: NvpOriginHealth, mbps: Double?, host: String?) {
        guard isCurrent, activity.playing else { return }
        emit(PlaybackSpeedObservation(health, mbps: mbps, server: PlaybackSpeedServer(host: host)))
    }

    /// Non-renewable proxy streams have no link monitor. Their existing
    /// heartbeat can read the local counters on an already-open socket.
    /// No additional clock, reconnect or remote request.
    @discardableResult
    func sampleIfNeeded(cacheKey: String, host: String?) -> Task<Void, Never>? {
        guard source == nil, isCurrent, activity.playing, !cacheKey.isEmpty, poll == nil else { return nil }
        let now = uptime()
        guard now - lastPoll >= PlaybackLinkRenewer.sampleInterval else { return nil }
        lastPoll = now
        let server = PlaybackSpeedServer(host: host)
        let localStats = localStats
        poll = Task { [weak self] in
            let health = await localStats(cacheKey)
            guard !Task.isCancelled, let self else { return }
            self.poll = nil
            guard self.isCurrent, self.activity.playing, self.source == nil else { return }
            guard let health, let key = health.key, key.lowercased() == cacheKey.lowercased() else {
                self.meter.reset()
                return
            }
            // A quick-start replacement can use the same server. Compare
            // process-local identities without keeping either file key.
            if server != self.previousServer || self.previousFile != cacheKey.hashValue {
                self.meter.reset()
                self.previousServer = server
                self.previousFile = cacheKey.hashValue
            }
            let bytes = health.fetchedBytes.flatMap { $0 >= 0 ? $0 : nil }
            let rate = self.meter.observe(bytes: bytes, connections: health.connections,
                                          aheadSeconds: health.aheadSeconds, targetAheadSeconds: health.targetAheadSeconds,
                                          at: self.uptime(), active: true)
            self.emit(PlaybackSpeedObservation(health, mbps: rate, server: server))
        }
        return poll
    }

    private func cancelPoll() {
        poll?.cancel()
        poll = nil
        meter.reset()
        previousServer = nil
        previousFile = nil
    }

    private func emit(_ sample: PlaybackSpeedObservation? = nil) {
        guard let startup, startup.isFinite else { return }
        events.yield(PlaybackSpeedUpdate(startupSeconds: startup, stalls: stalls,
                                        playing: activity.playing, observation: sample))
    }
}
