import Foundation

public enum SegmentKind: String, Codable, CaseIterable, Sendable { case song, action, dialogue }
public enum PlaybackEndReason: String, Codable, Sendable {
    case completed, quit, networkError, badCopy, incorrectTrack, bedtime, interrupted, unknown
}
public enum TrackKind: String, Codable, Sendable { case audio, subtitles }

public struct PlayerTelemetry: Codable, Sendable {
    public var fromSeconds: Double?
    public var toSeconds: Double?
    public var segment: SegmentKind?
    public var segmentConfidence: Double?
    public var stallSeconds: Double?
    public var track: TrackKind?
    public var trackUsable: Bool?
    public var endReason: PlaybackEndReason?

    public init(fromSeconds: Double? = nil, toSeconds: Double? = nil, segment: SegmentKind? = nil,
                segmentConfidence: Double? = nil, stallSeconds: Double? = nil, track: TrackKind? = nil,
                trackUsable: Bool? = nil, endReason: PlaybackEndReason? = nil) {
        self.fromSeconds = fromSeconds
        self.toSeconds = toSeconds
        self.segment = segment
        self.segmentConfidence = segmentConfidence
        self.stallSeconds = stallSeconds
        self.track = track
        self.trackUsable = trackUsable
        self.endReason = endReason
    }
}

public enum PlaybackStop: String, Codable, Sendable { case finished, continued, interrupted, dislike, unknown }

public enum PlaybackLearning {
    static func sessions(_ events: [Event]) -> [[Event]] {
        let playback: Set<Signal> = [.start, .progress, .finish, .abandon, .seek, .stall, .trackSwitch, .sessionEnd]
        let recorded = events.filter { playback.contains($0.signal) && ($0.playbackSession ?? $0.session) != nil }
        return Dictionary(grouping: recorded) { "\($0.profile):\($0.title):\($0.playbackSession ?? $0.session ?? "")" }
            .values.map { $0.sorted { ($0.date, $0.key) < ($1.date, $1.key) } }
    }

    public static func classify(_ events: [Event], usualBedtime: Int? = nil) -> PlaybackStop {
        guard let end = events.last(where: { $0.signal == .sessionEnd }) else { return .unknown }
        let prior = events.filter { $0.date <= end.date }
        let reason = end.telemetry?.endReason ?? .unknown
        if reason == .completed || end.value >= 0.9 || prior.contains(where: { $0.signal == .finish }) { return .finished }
        if [.networkError, .badCopy, .incorrectTrack, .bedtime, .interrupted].contains(reason) { return .interrupted }
        let stalls = prior.filter { $0.signal == .stall }.reduce(0) { $0 + max(0, $1.telemetry?.stallSeconds ?? $1.value) }
        let elapsed = max(1, end.date.timeIntervalSince(prior.first?.date ?? end.date))
        let tracks = prior.filter { $0.signal == .trackSwitch && end.date.timeIntervalSince($0.date) <= 120 }
        if stalls >= 15 || stalls >= 3 && stalls / elapsed > 0.12 ||
            tracks.contains(where: { $0.telemetry?.trackUsable == false }) || tracks.count >= 3 { return .interrupted }
        if let usualBedtime {
            let minute = localMinute(end)
            if min(abs(usualBedtime - minute), 1440 - abs(usualBedtime - minute)) <= 25 { return .interrupted }
        }
        if end.value >= 0.2 { return .continued }
        return reason == .quit ? .dislike : .unknown
    }

    public static func boredomMap(_ events: [Event]) -> [SegmentKind: Double] {
        var counts = [SegmentKind: (score: Double, confidence: Double)]()
        // Ignore scrubbing clusters, intros/credits and events with uncertain audio labels.
        let seeks = events.filter { $0.signal == .seek }.sorted { $0.date < $1.date }
        for (index, seek) in seeks.enumerated() {
            guard let telemetry = seek.telemetry, let from = telemetry.fromSeconds, let to = telemetry.toSeconds,
                  let segment = telemetry.segment, let confidence = telemetry.segmentConfidence, confidence >= 0.6,
                  min(from, to) >= 60, seek.durationSeconds.map({ max(from, to) < $0 - 120 }) ?? true,
                  (8...150).contains(abs(to - from)) else { continue }
            if index > 0, seeks[index - 1].session == seek.session,
               seeks[index - 1].playbackSession == seek.playbackSession,
               seek.date.timeIntervalSince(seeks[index - 1].date) < 4 { continue }
            counts[segment, default: (0, 0)].score += (from > to ? 1 : -1) * bounded(confidence)
            counts[segment, default: (0, 0)].confidence += bounded(confidence)
        }
        return counts.mapValues { $0.score / ($0.confidence + 3) }
    }

    static func effective(_ events: [Event], usualBedtime: Int?) -> [Event] {
        var removed = Set<String>()
        var synthesizedEvents = [Event]()
        for session in sessions(events) {
            guard let last = session.last(where: { $0.signal == .sessionEnd }) else { continue }
            let classification = classify(session, usualBedtime: usualBedtime)
            let reportedAbandons = Set(session.filter { $0.signal == .abandon }.map(\.key))
            if classification != .dislike { removed.formUnion(reportedAbandons) }
            let signal: Signal
            switch classification {
            case .finished where !session.contains(where: { $0.signal == .finish }): signal = .finish
            case .dislike where reportedAbandons.isEmpty: signal = .abandon
            default: continue
            }
            var synthesized = Event(key: last.key + ":classified", profile: last.profile, title: last.title, date: last.date,
                                    source: last.source, signal: signal, value: signal == .finish ? 1 : last.value)
            synthesized.session = last.session
            synthesized.playbackSession = last.playbackSession
            synthesized.impression = last.impression
            synthesized.row = last.row
            synthesized.lane = last.lane
            synthesized.season = last.season
            synthesized.episode = last.episode
            synthesizedEvents.append(synthesized)
        }
        return events.filter { !removed.contains($0.key) } + synthesizedEvents
    }

    static func localMinute(_ event: Event) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = event.timezoneOffsetMinutes.flatMap { TimeZone(secondsFromGMT: $0 * 60) } ?? .current
        let parts = calendar.dateComponents([.hour, .minute], from: event.date)
        return (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
    }

    static func bedtime(_ events: [Event]) -> Int? {
        let groups = Dictionary(grouping: events.filter { $0.signal == .sessionEnd && $0.telemetry?.endReason == .bedtime }) {
            (localMinute($0) + 720) % 1440 / 30
        }
        if let best = groups.max(by: { ($0.value.count, $0.key) < ($1.value.count, $1.key) }), best.value.count >= 2 {
            return (best.key * 30 + 15 + 720) % 1440
        }
        let lateStops = events.filter { $0.signal == .sessionEnd }.map(localMinute).filter { $0 >= 1260 || $0 <= 180 }
            .map { ($0 + 720) % 1440 }.sorted()
        return lateStops.count >= 5 ? (lateStops[lateStops.count / 2] + 720) % 1440 : nil
    }
}
