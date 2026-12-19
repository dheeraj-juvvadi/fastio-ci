import Foundation
import Observation

/// The inspector needs neither a provider grant nor a source URL. Project the
/// delivery at the point where its outcome is known, before retaining anything.
struct IntegrationsEvent: Identifiable, Equatable, Sendable {
    enum Outcome: Equatable, Sendable { case pending, sent, failed }

    let id: UUID
    let profile: UUID
    let provider: TrackingProviderId
    let action: TrackingScrobbleAction
    let key: String
    let title: String
    let at: Date
    private(set) var percent: Int?
    private(set) var lastAt: Date
    private(set) var deliveries = 1
    private(set) var lastID: UUID
    let outcome: Outcome

    init(id: UUID, profile: UUID, provider: TrackingProviderId, action: TrackingScrobbleAction,
         entry: WatchHistoryEntry, percent: Double, outcome: Outcome) {
        self.id = id
        lastID = id
        self.profile = profile
        self.provider = provider
        self.action = action
        key = WatchHistory.key(itemID: entry.itemID, season: entry.season, episode: entry.episode)
        if let season = entry.season, let episode = entry.episode {
            title = "\(entry.title) S\(season) E\(episode)"
        } else {
            title = entry.title
        }
        at = entry.updatedAt
        lastAt = at
        self.percent = percent.isFinite && (0...100).contains(percent) ? Int(percent.rounded()) : nil
        self.outcome = outcome
    }

    /// The player sends progress as repeated "start" calls. Retain the
    /// first and last timestamps and the actual count, including on seeks.
    mutating func mergeProgress(_ next: Self) -> Bool {
        let gap = next.at.timeIntervalSince(lastAt)
        guard action == .start, next.action == .start, outcome == .sent, next.outcome == .sent,
              next.profile == profile, next.provider == provider, next.key == key,
              gap >= 0, gap <= 30, lastID != next.id else { return false }
        let calendar = Calendar.current
        let before = calendar.component(.hour, from: lastAt)
        let after = calendar.component(.hour, from: next.at)
        guard !(before < 18 && after >= 18), !(before < 4 && after >= 4) else { return false }
        lastID = next.id
        lastAt = next.at
        percent = next.percent
        deliveries += 1
        return true
    }
}

/// A bounded, session-only delivery log. A parked stop and the acknowledgement
/// of its retry have the same id. A failure is never inferred from silence.
@MainActor @Observable
final class IntegrationsActivity {
    static let shared = IntegrationsActivity()
    static let capacity = 256
    @ObservationIgnored private(set) var events = [IntegrationsEvent]()
    private(set) var revision = 0

    func record(_ request: ScrobbleRequest, _ outcome: IntegrationsEvent.Outcome) {
        append(IntegrationsEvent(id: request.id, profile: request.target.profileID,
                                 provider: request.target.provider, action: request.action,
                                 entry: request.entry, percent: request.percent, outcome: outcome))
    }

    func append(_ event: IntegrationsEvent) {
        guard event.at.timeIntervalSinceReferenceDate.isFinite else { return }
        if let index = events.firstIndex(where: { $0.id == event.id || $0.lastID == event.id }) {
            let old = events[index]
            guard old.profile == event.profile, old.provider == event.provider,
                  old.outcome == .pending, old != event else { return }
            events[index] = event
        } else {
            if let index = events.lastIndex(where: { $0.profile == event.profile && $0.provider == event.provider }) {
                var previous = events[index]
                if previous.mergeProgress(event) {
                    events[index] = previous
                    revision &+= 1
                    return
                }
            }
            if events.count == Self.capacity { events.removeFirst() }
            events.append(event)
        }
        revision &+= 1
    }

    func clear(profile: UUID, entryKey: String? = nil, provider: TrackingProviderId? = nil) {
        let remaining = events.filter {
            $0.profile != profile || (entryKey != nil && entryKey != $0.key)
                || (provider != nil && provider != $0.provider)
        }
        if remaining.count != events.count {
            events = remaining
            revision &+= 1
        }
    }
}

struct IntegrationsTimeline: Equatable, Sendable {
    struct Lane: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let percent: Int?
        let marks: [IntegrationsEvent]
        let intervals: [DateInterval]
    }

    let heading: String
    let start: Date
    let end: Date
    let ticks: [Date]
    let lanes: [Lane]
    let recent: [IntegrationsEvent]
    let sent: Int
    let failed: Int
    let pending: Int
    let latest: [TrackingProviderId: IntegrationsEvent]

    init(events: [IntegrationsEvent], profile: UUID?, now: Date, calendar: Calendar = .current) {
        let hour = calendar.component(.hour, from: now)
        let evening = hour >= 18 || hour < 4
        heading = evening ? "Tonight" : "Today"
        let day = calendar.startOfDay(for: now)
        let anchor = hour < 4 ? calendar.date(byAdding: .day, value: -1, to: day) ?? day : day
        let cutoff = evening
            ? calendar.date(bySettingHour: 18, minute: 0, second: 0, of: anchor) ?? anchor
            : day
        let owned = events.filter { $0.profile == profile && $0.at <= now }
        var last = [TrackingProviderId: IntegrationsEvent]()
        for event in owned where event.outcome == .sent {
            if let previous = last[event.provider], previous.lastAt > event.lastAt { continue }
            last[event.provider] = event
        }
        latest = last
        let sorted = owned.filter { $0.at >= cutoff }.sorted { $0.at < $1.at }
        recent = Array(sorted.reversed())
        sent = sorted.reduce(0) { $0 + ($1.outcome == .sent ? $1.deliveries : 0) }
        failed = sorted.count { $0.outcome == .failed }
        pending = sorted.count { $0.outcome == .pending }

        let first = sorted.first?.at ?? now
        let left = calendar.dateInterval(of: .hour, for: first)?.start ?? first
        let right = calendar.dateInterval(of: .hour, for: now)?.end ?? now.addingTimeInterval(3600)
        start = left
        end = right
        let hours = max(1, Int((right.timeIntervalSince(left) / 3600).rounded()))
        let step = max(1, (hours + 4) / 5)
        ticks = stride(from: 0, to: hours, by: step).map { left.addingTimeInterval(Double($0) * 3600) } + [right]

        var orderedKeys = [String]()
        var groups = [String: [IntegrationsEvent]]()
        for event in sorted {
            if groups[event.key] == nil { orderedKeys.append(event.key) }
            groups[event.key, default: []].append(event)
        }
        lanes = orderedKeys.compactMap { key in
            guard let marks = groups[key], let last = marks.last else { return nil }
            return Lane(id: key, title: last.title, percent: last.percent,
                        marks: marks, intervals: Self.intervals(in: marks))
        }
    }

    /// Pair start and pause/stop only within the same provider. A missing
    /// transition, lone stop or open start remains a tick, never an invented bar.
    private static func intervals(in marks: [IntegrationsEvent]) -> [DateInterval] {
        var starts = [TrackingProviderId: IntegrationsEvent]()
        var intervals = [DateInterval]()
        func close(_ mark: IntegrationsEvent, at date: Date) {
            if mark.at < date { intervals.append(DateInterval(start: mark.at, end: date)) }
        }
        for mark in marks {
            switch mark.action {
            case .start:
                if let prior = starts.updateValue(mark, forKey: mark.provider) {
                    close(prior, at: prior.lastAt)
                }
            case .pause, .stop:
                if let prior = starts.removeValue(forKey: mark.provider) { close(prior, at: mark.at) }
            }
        }
        for prior in starts.values { close(prior, at: prior.lastAt) }
        return intervals.sorted { $0.start < $1.start }
    }

    func fraction(_ instant: Date) -> Double {
        min(1, max(0, instant.timeIntervalSince(start) / max(1, end.timeIntervalSince(start))))
    }

    /// Tick spacing can be uneven when the last hour falls between two steps.
    /// Reserve both endpoint labels before placing any intermediate times.
    func visibleTicks(width: Double) -> [Date] {
        guard width >= 90 else { return [start] }
        var result = [start]
        var previous = 19.0
        for date in ticks.dropFirst().dropLast() {
            let position = width * fraction(date)
            guard position - previous >= 52, width - 19 - position >= 52 else { continue }
            result.append(date)
            previous = position
        }
        result.append(end)
        return result
    }

    @concurrent static func project(_ events: [IntegrationsEvent], profile: UUID?, now: Date) async -> Self {
        Self(events: events, profile: profile, now: now)
    }
}
