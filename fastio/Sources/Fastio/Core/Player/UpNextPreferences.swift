import Foundation

public struct UpNextPreferences: Codable, Hashable, Sendable {
    public enum Mode: String, CaseIterable, Codable, Sendable { case percentage, minutes }
    static let minimumDuration = 121.0
    public var preferGroup = true
    public var reuseGroup = false
    public var allowManualFallback = true
    public var mode = Mode.percentage
    public var percentage = 99.0
    public var minutes = 2.0
    /// "Are you still watching?" (Nuvio `still_watching_enabled`). Off by default.
    public var stillWatching = false
    /// Consecutive automatic episodes before asking, 2...6 (Nuvio default 3).
    public var stillWatchingThreshold = 3

    func cardPosition(duration: Double) -> Double? {
        guard duration.isFinite, duration >= Self.minimumDuration else { return nil }
        switch mode {
        case .percentage: return duration * min(100, max(97, percentage)) / 100
        case .minutes: return max(0, duration - 60 * min(3.5, max(0, minutes)))
        }
    }

    func shouldPreload(position: Double, duration: Double, wait: Int) -> Bool {
        guard let card = cardPosition(duration: duration), position.isFinite, position > 0, position < duration else { return false }
        return position >= max(0, card - Double(max(10, min(30, wait))))
    }
}

extension UpNextPreferences {
    /// Every key is optional: preferences saved before a field existed keep
    /// their other values instead of falling back to all defaults.
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        preferGroup = (try? c.decodeIfPresent(Bool.self, forKey: .preferGroup)) ?? preferGroup
        reuseGroup = (try? c.decodeIfPresent(Bool.self, forKey: .reuseGroup)) ?? reuseGroup
        allowManualFallback = (try? c.decodeIfPresent(Bool.self, forKey: .allowManualFallback)) ?? allowManualFallback
        mode = (try? c.decodeIfPresent(Mode.self, forKey: .mode)) ?? mode
        percentage = (try? c.decodeIfPresent(Double.self, forKey: .percentage)) ?? percentage
        minutes = (try? c.decodeIfPresent(Double.self, forKey: .minutes)) ?? minutes
        stillWatching = (try? c.decodeIfPresent(Bool.self, forKey: .stillWatching)) ?? stillWatching
        stillWatchingThreshold = StillWatching.clamp(
            (try? c.decodeIfPresent(Int.self, forKey: .stillWatchingThreshold)) ?? stillWatchingThreshold)
    }
}

struct EpisodeReleaseGroup: Equatable, Sendable {
    let name: String
    let provider: String

    init?(stream: Stream, provider: String?) {
        guard let name = stream.behaviorHints?.bingeGroup?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty, let provider, !provider.isEmpty else { return nil }
        self.name = name
        self.provider = provider
    }

    static func saved(_ memory: RememberedStreamSource?, for video: Video?, preferences: UpNextPreferences) -> Self? {
        guard preferences.preferGroup, preferences.reuseGroup, let memory, let video,
              memory.mediaType == "series", memory.season != video.season || memory.episode != video.episode else { return nil }
        return Self(stream: memory.stream, provider: memory.addonID?.uuidString ?? memory.addonManifest)
    }

    static func pickerCandidates(_ candidates: [ScoredStream], selection: StreamSelectionSettings,
                                 group: Self?, explicitSelection: Bool) -> [ScoredStream] {
        guard !explicitSelection else { return [] }
        let manual = selection.autoplayMode == .manual
        guard !manual || group != nil else { return [] }
        var effective = selection
        if manual { effective.autoplayMode = .firstStream }
        let ranked = StreamSelectionProjection.autoplayCandidates(candidates, selection: effective)
        guard let group else { return ranked }
        let matching = StreamSelectionProjection.autoplayCandidates(candidates.filter(group.matches), selection: effective)
        return manual ? matching : matching + ranked.filter { !group.matches($0) }
    }

    func matches(_ row: ScoredStream) -> Bool {
        EpisodeReleaseGroup(stream: row.stream, provider: row.providerID) == self
    }
}

struct UpNextAction {
    /// What the OSC wrote to `user-data/fastio-next` as `kind|session`.
    enum Request: Equatable, Sendable {
        /// Play now, Continue, a media key or an agent: an explicit advance.
        case play
        /// The card's countdown finished on its own.
        case automatic
        case dismiss
        /// The card is up and the app flagged it to ask "still watching?".
        case ask
        /// Exit on the "still watching?" card.
        case exit
    }

    private(set) var dismissed = false

    mutating func clicked(_ payload: String?, session: UUID) -> Bool {
        request(payload, session: session) == .play
    }

    /// `holdAutomatic` turns the card's own countdown into a question when
    /// the still-watching prompt is due, without spending the card.
    mutating func request(_ payload: String?, session: UUID, holdAutomatic: Bool = false) -> Request? {
        guard !dismissed, let payload, payload.utf8.count < 64, let bar = payload.firstIndex(of: "|"),
              payload[payload.index(after: bar)...] == session.uuidString else { return nil }
        switch payload[..<bar] {
        case "play": dismissed = true; return .play
        case "auto":
            if holdAutomatic { return .ask }
            dismissed = true
            return .automatic
        case "dismiss": dismissed = true; return .dismiss
        case "ask": return .ask
        case "exit": return .exit
        default: return nil
        }
    }

    mutating func dismiss() { dismissed = true }

    mutating func atEnd(enabled: Bool, ready: Bool, position: Double, duration: Double) -> Bool {
        guard !dismissed, enabled, ready, duration >= UpNextPreferences.minimumDuration, position >= duration - 1.5 else { return false }
        dismissed = true
        return true
    }
}
