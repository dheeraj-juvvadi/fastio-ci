import AppKit
import MediaPlayer

/// What the system Now Playing tile shows for the active embedded session.
/// Pure value: built from session state, compared before every publish so an
/// unchanged state never reaches MediaPlayer (no update loops, no churn).
struct NowPlayingSnapshot: Equatable, Sendable {
    var title: String
    var subtitle: String?
    var duration: Double
    var elapsed: Double
    var paused: Bool
    var rate: Double
    var hasNext: Bool

    static func subtitle(season: Int?, episode: Int?) -> String? {
        switch (season, episode) {
        case let (s?, e?): return "S\(s) · E\(e)"
        case let (s?, nil): return "Season \(s)"
        case let (nil, e?): return "Episode \(e)"
        default: return nil
        }
    }

    /// The rate MediaPlayer extrapolates the elapsed time with.
    var effectiveRate: Double { paused ? 0 : (rate.isFinite && rate > 0 ? rate : 1) }

    var info: [String: Any] {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(0, elapsed.isFinite ? elapsed : 0),
            MPNowPlayingInfoPropertyPlaybackRate: effectiveRate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0
        ]
        if let subtitle { info[MPMediaItemPropertyArtist] = subtitle }
        if duration.isFinite, duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        return info
    }

    /// True when `self` must be published after `previous`, which was
    /// published `interval` seconds ago. Elapsed time alone never forces a
    /// publish while it matches what the system is extrapolating (within
    /// `tolerance`), so steady playback costs nothing.
    func needsPublish(after previous: NowPlayingSnapshot?, interval: TimeInterval,
                      tolerance: Double = 1.5) -> Bool {
        guard let previous else { return true }
        if title != previous.title || subtitle != previous.subtitle || paused != previous.paused
            || hasNext != previous.hasNext || abs(effectiveRate - previous.effectiveRate) > 0.001
            || abs(duration - previous.duration) > 0.5 { return true }
        let expected = previous.elapsed + max(0, interval) * previous.effectiveRate
        return abs(elapsed - expected) > tolerance
    }
}

/// A remote command (media key, AirPods, Control Center, PiP-less tile).
enum RemoteAction: Equatable, Sendable {
    case play, pause, toggle
    case seek(to: Double)
    case skip(by: Double)
    case next

    static let skipInterval: Double = 10

    /// The mpv command for every action except `.next`, which the session
    /// routes through its Up Next gate instead.
    var mpvCommand: [String]? {
        switch self {
        case .play: return ["set", "pause", "no"]
        case .pause: return ["set", "pause", "yes"]
        case .toggle: return ["cycle", "pause"]
        case let .seek(to): return to.isFinite ? ["seek", String(format: "%.3f", max(0, to)), "absolute"] : nil
        case let .skip(by): return by.isFinite && by != 0 ? ["seek", String(format: "%.3f", by), "relative"] : nil
        case .next: return nil
        }
    }
}

@MainActor
protocol NowPlayingClient: AnyObject {
    /// Returns false when the action was not applied (e.g. no next episode).
    func perform(_ action: RemoteAction) -> Bool
}

/// The MediaPlayer side, abstracted so the bridge is testable headless.
@MainActor
protocol NowPlayingSystem: AnyObject {
    func publish(_ info: [String: Any]?, state: MPNowPlayingPlaybackState)
    func setArtwork(_ image: CGImage?)
    /// Installs handlers once; `handler` returns whether the action applied.
    func install(_ handler: @escaping @MainActor (RemoteAction) -> Bool)
    func uninstall()
    func setNextEnabled(_ enabled: Bool)
}

/// One owner of the app-wide MediaPlayer state at a time: the active
/// embedded session. Nothing runs and nothing is registered while no session
/// is attached.
@MainActor
final class NowPlayingBridge {
    static let shared = NowPlayingBridge(system: MediaPlayerSystem())

    private let system: NowPlayingSystem
    private let clock: () -> TimeInterval
    private var owner: UUID?
    private weak var client: NowPlayingClient?
    private var last: NowPlayingSnapshot?
    private var lastAt: TimeInterval = 0
    private var nextEnabled: Bool?
    private(set) var publishCount = 0

    init(system: NowPlayingSystem, clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.system = system
        self.clock = clock
    }

    var isAttached: Bool { owner != nil }

    func attach(owner id: UUID, client: NowPlayingClient) {
        if owner == id { self.client = client; return }
        if owner != nil { clearSystem() }
        owner = id
        self.client = client
        last = nil
        nextEnabled = nil
        system.install { [weak self] action in
            guard let self, let client = self.client else { return false }
            return client.perform(action)
        }
    }

    func update(_ snapshot: NowPlayingSnapshot, owner id: UUID) {
        guard owner == id else { return }
        let now = clock()
        guard snapshot.needsPublish(after: last, interval: now - lastAt) else { return }
        if nextEnabled != snapshot.hasNext {
            nextEnabled = snapshot.hasNext
            system.setNextEnabled(snapshot.hasNext)
        }
        last = snapshot
        lastAt = now
        publishCount += 1
        system.publish(snapshot.info, state: snapshot.paused ? .paused : .playing)
    }

    func setArtwork(_ image: CGImage?, owner id: UUID) {
        guard owner == id else { return }
        system.setArtwork(image)
    }

    func detach(owner id: UUID) {
        guard owner == id else { return }
        clearSystem()
    }

    private func clearSystem() {
        owner = nil
        client = nil
        last = nil
        nextEnabled = nil
        system.uninstall()
        system.publish(nil, state: .stopped)
    }
}

/// The real MediaPlayer implementation.
@MainActor
final class MediaPlayerSystem: NowPlayingSystem {
    private var tokens: [(MPRemoteCommand, Any)] = []
    private var info: [String: Any]?
    private var artwork: MPMediaItemArtwork?

    func publish(_ info: [String: Any]?, state: MPNowPlayingPlaybackState) {
        let center = MPNowPlayingInfoCenter.default()
        self.info = info
        if info == nil { artwork = nil }
        center.nowPlayingInfo = merged()
        center.playbackState = state
    }

    func setArtwork(_ image: CGImage?) {
        artwork = image.map { image in
            let size = CGSize(width: image.width, height: image.height)
            let ns = NSImage(cgImage: image, size: size)
            return MPMediaItemArtwork(boundsSize: size) { _ in ns }
        }
        if info != nil { MPNowPlayingInfoCenter.default().nowPlayingInfo = merged() }
    }

    private func merged() -> [String: Any]? {
        guard var info else { return nil }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        return info
    }

    func install(_ handler: @escaping @MainActor (RemoteAction) -> Bool) {
        uninstall()
        let center = MPRemoteCommandCenter.shared()
        func add(_ command: MPRemoteCommand, _ map: @escaping (MPRemoteCommandEvent) -> RemoteAction?) {
            command.isEnabled = true
            let token = command.addTarget { event in
                guard let action = map(event) else { return .commandFailed }
                let applied = MainActor.assumeIsolated { handler(action) }
                return applied ? .success : .noActionableNowPlayingItem
            }
            tokens.append((command, token))
        }
        add(center.playCommand) { _ in .play }
        add(center.pauseCommand) { _ in .pause }
        add(center.togglePlayPauseCommand) { _ in .toggle }
        add(center.changePlaybackPositionCommand) { event in
            (event as? MPChangePlaybackPositionCommandEvent).map { .seek(to: $0.positionTime) }
        }
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: RemoteAction.skipInterval)]
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: RemoteAction.skipInterval)]
        add(center.skipForwardCommand) { event in
            .skip(by: (event as? MPSkipIntervalCommandEvent)?.interval ?? RemoteAction.skipInterval)
        }
        add(center.skipBackwardCommand) { event in
            .skip(by: -((event as? MPSkipIntervalCommandEvent)?.interval ?? RemoteAction.skipInterval))
        }
        add(center.nextTrackCommand) { _ in .next }
        center.nextTrackCommand.isEnabled = false
        center.previousTrackCommand.isEnabled = false
    }

    func setNextEnabled(_ enabled: Bool) {
        MPRemoteCommandCenter.shared().nextTrackCommand.isEnabled = enabled
    }

    func uninstall() {
        for (command, token) in tokens {
            command.removeTarget(token)
            command.isEnabled = false
        }
        tokens.removeAll()
    }
}
