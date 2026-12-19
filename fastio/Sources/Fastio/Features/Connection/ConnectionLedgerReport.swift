import Foundation

enum ConnectionLedgerRange: String, CaseIterable, Sendable {
    case day = "24 h"
    case week = "7 days"
    case month = "30 days"

    var intervals: Int {
        switch self {
        case .day: 6
        case .week: 7
        case .month: 30
        }
    }
}

struct ConnectionLedgerReport: Equatable, Sendable {
    struct Group: Equatable, Identifiable, Sendable {
        let id: Date
        let label: String
        var plays: [PlaybackSpeedPlay] = []
    }

    struct Server: Equatable, Identifiable, Sendable {
        let id: PlaybackSpeedServer
        let mbps: Double?
        let count: Int
        let current: Bool
    }

    let range: ConnectionLedgerRange
    let plays: [PlaybackSpeedPlay]
    let groups: [Group]
    let servers: [Server]
    let measured: Int
    let median: Double?
    let maximum: Double
    let slowest: PlaybackSpeedPlay?
    let medianStart: Double?
    let stalls: Int
    let stalledPlays: Int
    let liveID: UUID?
    let isPlaying: Bool
    let canClear: Bool
    let problem: PlaybackSpeedSnapshot.Problem?

    init(_ snapshot: PlaybackSpeedSnapshot, range: ConnectionLedgerRange, now: Date, calendar: Calendar = .current) {
        self.range = range
        let today = calendar.startOfDay(for: now)
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        switch range {
        case .day: formatter.dateFormat = "HH:mm"
        case .week: formatter.dateFormat = "EEE d"
        case .month: formatter.dateFormat = "MMM d"
        }
        let starts: [Date] = (0..<range.intervals).compactMap { index in
            let remaining = range.intervals - index
            if range == .day { return now.addingTimeInterval(-Double(remaining) * 4 * 3600) }
            return calendar.date(byAdding: .day, value: 1 - remaining, to: today)
        }
        var buckets = starts.map { Group(id: $0, label: formatter.string(from: $0)) }
        let begin = starts.first ?? now
        let rows = snapshot.plays.filter { $0.startedAt >= begin && $0.startedAt <= now && $0.valid }
            .sorted { $0.startedAt > $1.startedAt }
        let rates = rows.compactMap(\.medianMbps)
        var byServer: [PlaybackSpeedServer: [Double]] = [:]
        for play in rows.reversed() {
            if play.medianMbps != nil, let index = starts.lastIndex(where: { $0 <= play.startedAt }) {
                buckets[index].plays.append(play)
            }
            for rate in play.servers { byServer[rate.server, default: []].append(rate.mbps) }
        }
        let current = rows.first { $0.id == snapshot.liveID }
        if let server = current?.lastServer, byServer[server] == nil { byServer[server] = [] }
        servers = byServer.map { key, values in
            Server(id: key, mbps: PlaybackSpeedAccumulator.median(values),
                   count: values.count, current: key == current?.lastServer)
        }.sorted { lhs, rhs in
            let left = lhs.mbps ?? -1, right = rhs.mbps ?? -1
            return left == right ? lhs.id.label < rhs.id.label : left > right
        }
        plays = rows
        groups = buckets
        measured = rates.count
        median = PlaybackSpeedAccumulator.median(rates)
        maximum = rates.max() ?? 0
        slowest = rows.filter { $0.medianMbps != nil }.min { ($0.medianMbps ?? 0) < ($1.medianMbps ?? 0) }
        medianStart = PlaybackSpeedAccumulator.median(rows.map(\.startupSeconds))
        stalls = rows.reduce(0) { $0 + $1.stalls }
        stalledPlays = rows.count { $0.stalls > 0 }
        liveID = current?.id
        isPlaying = current != nil && snapshot.isPlaying
        canClear = snapshot.savedCount > 0 || snapshot.problem != nil
        problem = snapshot.problem
    }

    func inspected(_ id: UUID?) -> PlaybackSpeedPlay? {
        if let id, let selected = plays.first(where: { $0.id == id }) { return selected }
        if let liveID, let current = plays.first(where: { $0.id == liveID }) { return current }
        return plays.first
    }
}

extension PlaybackSpeedHistory {
    /// Reduce and format the bounded series off the UI thread. A hidden
    /// chapter has no consumer and does not build reports.
    func connectionReport(_ snapshot: PlaybackSpeedSnapshot, range: ConnectionLedgerRange,
                          now: Date) -> ConnectionLedgerReport {
        ConnectionLedgerReport(snapshot, range: range, now: now)
    }
}

enum ConnectionLedgerFormat {
    static func number(_ value: Double) -> String {
        if value > 0 && value < 0.1 { return "<0.1" }
        return value.formatted(.number.precision(.fractionLength(0...1)))
    }

    static func speed(_ value: Double) -> String { "\(number(value)) Mbps" }
    static func seconds(_ value: Double) -> String { "\(number(value)) s" }
    static func plays(_ count: Int) -> String { count == 1 ? "1 play" : "\(count) plays" }
    static func stalls(_ count: Int) -> String { count == 1 ? "1 stall" : "\(count) stalls" }
    static func date(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }
}

struct ConnectionLedgerCheck: Identifiable, Equatable {
    enum State { case attention, clear, fact, unknown }
    let title: String
    let detail: String
    let state: State
    var id: String { title }

    /// These are next steps based on evidence, not a claim that a sampled
    /// wait caused a stall at a different point in the play.
    static func suggestion(for play: PlaybackSpeedPlay) -> String? {
        guard play.stalls > 0 else { return nil }
        if play.originDown { return "The source stopped responding. Try another release if it happens again." }
        if let rate = play.medianMbps, let bitrate = play.bitrateMbps, rate < bitrate {
            return "Median speed fell below the stream estimate. Try a lower-bitrate release."
        }
        if (play.throttleRemaining ?? 0) > 0 {
            return "The provider asked Fastio to wait. Try another source if this keeps happening."
        }
        if (play.budgetRemaining ?? 0) > 0 {
            return "Fastio waited for a request slot. Try pausing other downloads."
        }
        if play.minimumAhead == 0 { return "The buffer ran out. Review read-ahead in Buffer settings." }
        return "The readings don’t show a clear cause for the stalls."
    }

    static func checks(for play: PlaybackSpeedPlay) -> [Self] {
        typealias F = ConnectionLedgerFormat
        func check(_ title: String, _ detail: String?, _ state: State = .fact) -> Self {
            Self(title: title, detail: detail ?? "Not reported", state: detail == nil ? .unknown : state)
        }
        func wait(_ title: String, _ remaining: Double?) -> Self {
            guard let remaining else { return check(title, nil) }
            if remaining == 0 { return check(title, "No wait observed", .clear) }
            return check(title, "Up to \(F.seconds(remaining)) remaining", .attention)
        }
        let ahead = play.minimumAhead.map { low in
            "Low of \(F.seconds(low))" + (play.targetAhead.map { " · \(F.seconds($0)) target" } ?? "")
        }
        let bitrate = play.bitrateMbps.map { estimate in
            F.speed(estimate) + " estimate" + (play.medianMbps.map { " · \(F.speed($0)) received" } ?? "")
        }
        let below = (play.medianMbps ?? .infinity) < (play.bitrateMbps ?? 0)
        return [
            check("Server", play.originDown ? "Source stopped responding" : play.lastServer?.label,
                  play.originDown ? .attention : .fact),
            wait("Provider throttle", play.throttleRemaining),
            wait("Request budget", play.budgetRemaining),
            check("Read-ahead", ahead, play.minimumAhead == 0 && play.stalls > 0 ? .attention : .fact),
            check("Connections", play.peakConnections.map { "Up to \($0) open" }),
            check("Stream bitrate", bitrate, below ? .attention : .fact)
        ]
    }
}
