import Combine
import FastioRecs
import FastioRecsBridge
import Foundation

@MainActor
final class ForYouPlayback {
    private let identity: PlaybackIdentity
    private let media: RecsMedia
    private let context: ForYouHost.Context
    private let session: String
    private var started = false
    private var ended = false
    private var finished = false
    private var lastProgress: TimeInterval = 0
    private var lastPosition: Double?
    private var stall: TimeInterval?
    private var profileChanges: AnyCancellable?
    private var seekRetired = false
    private var seekFrom: (position: Double, source: SeekAudioInput?, audio: String?)?
    private lazy var seekEvents = RecsSeekRecorder(current: { [weak self] in
        guard let self, !self.ended, !self.seekRetired,
              Settings.shared.activeProfileID?.uuidString.lowercased() == self.context.profile,
              let active = ForYouHost.shared.context(for: self.media) else { return false }
        return active.profile == self.context.profile && active.session == self.context.session
    }, publish: { [weak self] date, duration, telemetry in
        self?.record(.seek, duration: duration, telemetry: telemetry, at: date)
    })
    private var audio: String?
    private var subtitles: String?

    convenience init?(identity: PlaybackIdentity, session: UUID) {
        self.init(identity: identity, session: session, profileID: Settings.shared.activeProfileID)
    }

    init?(identity: PlaybackIdentity, session: UUID, profileID: UUID?) {
        guard let profileID, Settings.shared.activeProfileID == profileID,
              let media = RecsMedia(id: identity.itemID, type: identity.mediaType),
              let context = ForYouHost.shared.context(for: media),
              context.profile == profileID.uuidString.lowercased() else { return nil }
        self.identity = identity
        self.media = media
        self.context = context
        self.session = session.uuidString
        profileChanges = Settings.shared.$activeProfileID.removeDuplicates().dropFirst().sink { [weak self] next in
            guard let self, next != profileID else { return }
            self.seekRetired = true
            self.seekFrom = nil
            self.seekEvents.discard()
        }
    }

    func start(position: Double, duration: Double) {
        guard !started, !ended else { return }
        started = true
        lastProgress = ProcessInfo.processInfo.systemUptime
        let history = WatchHistory.shared.entry(itemID: identity.itemID, season: identity.season, episode: identity.episode)
        if history?.watched == true || (history?.progress ?? 0) >= 0.9 {
            record(.rewatch, duration: duration)
        }
        record(.start, value: fraction(position, duration), duration: duration)
    }

    func sample(position: Double, duration: Double, paused: Bool, buffering: Bool, ready: Bool) {
        guard started, !ended else { return }
        let now = ProcessInfo.processInfo.systemUptime
        bufferingChanged(buffering && !paused, now: now)
        let progress = fraction(position, duration)
        if ready, !finished, progress >= 0.9, duration >= 121, seekFrom == nil {
            finish(duration: duration)
        }
        guard ready, !paused, !buffering, position != lastPosition, now - lastProgress >= 30 else { return }
        lastPosition = position
        lastProgress = now
        record(.progress, value: progress, duration: duration)
    }

    func seeking(_ active: Bool, position: Double, duration: Double, source: SeekAudioInput? = nil) {
        guard started, !ended, !seekRetired else { return }
        if active {
            seekEvents.flush()
            guard position.isFinite, position >= 0 else { seekFrom = nil; return }
            if seekFrom == nil { seekFrom = (position, source, audio) }
        } else if let from = seekFrom {
            seekFrom = nil
            let sameSource = source == from.source && audio == from.audio && stall == nil
            seekEvents.submit(from: from.position, to: position, duration: duration,
                              input: sameSource ? source : nil, audio: audio)
        }
    }

    /// Raw aid/sid from mpv. `counts: false` keeps the baseline only, while a
    /// track selector reports deliberate changes through `userSwitchedTrack`
    /// (its own automatic picks must not read as a preference change).
    func tracks(_ kind: TrackKind, value: String?, counts: Bool = true) {
        guard let value else { return }
        let before = kind == .audio ? audio : subtitles
        if kind == .audio {
            if let before, before != value { seekEvents.flush() }
            audio = value
        } else { subtitles = value }
        guard counts, started, !ended, let before, before != value else { return }
        record(.trackSwitch, telemetry: PlayerTelemetry(track: kind))
    }

    /// A change the viewer made on purpose, as classified by the track selector.
    func userSwitchedTrack(audio isAudio: Bool) {
        guard started, !ended else { return }
        record(.trackSwitch, telemetry: PlayerTelemetry(track: isAudio ? .audio : .subtitles))
    }

    func end(_ reason: PlaybackEndReason, position: Double, duration: Double) {
        guard started, !ended else { return }
        seekFrom = nil
        seekEvents.flush()
        profileChanges = nil
        if reason == .completed { finish(duration: duration) }
        bufferingChanged(false, now: ProcessInfo.processInfo.systemUptime)
        record(.sessionEnd, value: fraction(position, duration), duration: duration,
               telemetry: PlayerTelemetry(endReason: finished ? .completed : reason))
        ended = true
    }

    private func finish(duration: Double) {
        guard !finished else { return }
        finished = true
        record(.finish, duration: duration)
        ForYouHost.shared.didFinish()
    }

    func bufferingChanged(_ buffering: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard started, !ended else { return }
        if buffering {
            if stall == nil {
                seekEvents.flush()
                stall = now
            }
        } else if let beginning = stall {
            stall = nil
            let elapsed = now - beginning
            if elapsed >= 0.5 {
                record(.stall, value: elapsed, telemetry: PlayerTelemetry(stallSeconds: elapsed))
            }
        }
    }

    private func fraction(_ position: Double, _ duration: Double) -> Double {
        duration > 0 && duration.isFinite && position.isFinite ? min(1, max(0, position / duration)) : 0
    }

    private func record(_ signal: Signal, value: Double = 1, duration: Double? = nil,
                        telemetry: PlayerTelemetry? = nil, at date: Date = .now) {
        ForYouHost.shared.record(signal, media: media, value: value, at: date, context: context, playback: session,
                                 season: identity.season, episode: identity.episode,
                                 duration: duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }, telemetry: telemetry)
    }
}
