import Foundation

enum CloudRange: Int, CaseIterable, Sendable {
    case recent = 3, halfDay = 12, day = 24
    func hours(compact: Bool) -> Int { self == .recent && compact ? 2 : rawValue }
}

struct CloudWindow: Equatable, Sendable {
    let now: Date
    let start: Date
    let end: Date
    let ticks: [Date]
    var duration: TimeInterval { end.timeIntervalSince(start) }

    init(now: Date, range: CloudRange, compact: Bool, calendar: Calendar = .current) {
        self.now = now
        let hours = range.hours(compact: compact)
        let step = hours == 24 ? 4 : hours == 12 ? 2 : 1
        let hour = calendar.dateInterval(of: .hour, for: now)?.start ?? now
        var right = hour.addingTimeInterval(TimeInterval(step * 3600))
        if right.timeIntervalSince(now) < TimeInterval(hours * 180) { right.addTimeInterval(3600) }
        let left = right.addingTimeInterval(-TimeInterval(hours * 3600))
        start = left
        end = right
        ticks = stride(from: 0, through: hours, by: step).map { left.addingTimeInterval(TimeInterval($0 * 3600)) }
    }

    func fraction(_ date: Date) -> Double {
        max(0, min(1, date.timeIntervalSince(start) / duration))
    }

    struct Span: Equatable, Sendable {
        let start: Double
        let end: Double
        let forecast: Double
    }

    /// Fractions are clipped *after* checking intersection. This keeps a
    /// completely out-of-range run from becoming a ghost at the left edge.
    func span(_ run: CloudRun) -> Span? {
        let finish = run.ended ?? now
        guard run.started < end, finish > start, finish >= run.started else { return nil }
        let a = fraction(run.started)
        let b = fraction(finish)
        let projected = run.projected.map(fraction) ?? b
        return Span(start: a, end: max(b, projected), forecast: max(0, projected - b))
    }
}

struct CloudRun: Identifiable, Equatable, Sendable {
    let id: String
    let started: Date
    let ended: Date?
    let projected: Date?
}

struct CloudSlotPlan: Sendable {
    struct Lane: Identifiable, Equatable, Sendable {
        let id: Int
        let occupant: String?
        var runs: [CloudRun]
    }
    var capacity: Int?
    var used = 0
    var incomplete = false
    var lanes: [Lane] = []
    var slotByID: [String: Int] = [:]
    var queue: [String] = []
    var stalled: String?
    var omittedRuns = 0
    var omittedLanes = 0

    init() {}

    /// The API exposes active downloads and timestamps, not physical slot
    /// numbers. Give each active job a lane, then pack history backwards
    /// without overlapping it. Never use the last-edit time as the run end.
    init(jobs: [CloudJob], capacity: Int?, incomplete: Bool, now: Date) {
        self.capacity = capacity
        self.incomplete = incomplete
        let torbox = jobs.filter { $0.item.kind.provider == .torbox }
        queue = torbox.filter { $0.phase == .queued }.map(\.id)
        let active = torbox.filter(\.occupiesSlot).sorted {
            if $0.phase.laneOrder != $1.phase.laneOrder { return $0.phase.laneOrder < $1.phase.laneOrder }
            let left = $0.item.activity.created ?? .distantFuture
            let right = $1.item.activity.created ?? .distantFuture
            return left == right ? $0.id < $1.id : left < right
        }
        used = active.count
        stalled = active.first { $0.phase == .stalled }?.id
        let dayAgo = now.addingTimeInterval(-86400)
        let history = torbox.compactMap { job -> CloudRun? in
            guard job.item.ready, !job.occupiesSlot, let run = job.item.activity.run,
                  run.end > dayAgo, run.end <= now else { return nil }
            return CloudRun(id: job.id, started: run.start, ended: run.end, projected: nil)
        }.sorted { ($0.ended ?? .distantPast) > ($1.ended ?? .distantPast) }

        // Oversized accounts get a bounded scroll area, with every download
        // still available through the list. No untrusted quota drives a loop.
        let count = max(used, capacity ?? (history.isEmpty ? 0 : 1))
        omittedLanes = max(0, count - 24)
        for index in 0..<min(count, 24) {
            guard index < active.count else {
                lanes.append(Lane(id: index + 1, occupant: nil, runs: []))
                continue
            }
            let job = active[index]
            let info = job.item.activity
            let projected = job.phase == .downloading ? info.eta.map { now.addingTimeInterval($0) } : nil
            let start = min(info.created ?? now, now)
            let run = CloudRun(id: job.id, started: start, ended: nil, projected: projected)
            lanes.append(Lane(id: index + 1, occupant: job.id, runs: [run]))
            slotByID[job.id] = index + 1
        }
        for run in history {
            guard let end = run.ended, let index = lanes.indices.first(where: {
                lanes[$0].runs.count < 64 && (lanes[$0].runs.last?.started ?? now) >= end
            }) else { omittedRuns += 1; continue }
            lanes[index].runs.append(run)
            slotByID[run.id] = index + 1
        }
    }

    var summary: String {
        let count = capacity.map { "\(used) of \($0)" } ?? "\(used) active"
        return incomplete ? "\(used) known active" : count
    }
}
