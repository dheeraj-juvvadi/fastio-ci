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
    private(set) var dismissed = false

    mutating func clicked(_ payload: String?, session: UUID) -> Bool {
        guard !dismissed, let payload else { return false }
        switch payload {
        case "dismiss|" + session.uuidString: dismissed = true; return false
        case "play|" + session.uuidString: dismissed = true; return true
        default: return false
        }
    }

    mutating func atEnd(enabled: Bool, ready: Bool, position: Double, duration: Double) -> Bool {
        guard !dismissed, enabled, ready, duration >= UpNextPreferences.minimumDuration, position >= duration - 1.5 else { return false }
        dismissed = true
        return true
    }
}
