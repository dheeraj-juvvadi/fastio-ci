import CoreGraphics
import Foundation

/// The guide's visible time range. The ruler, every programme cell and the
/// now line use this one minutes→x mapping, so they cannot drift apart.
struct LiveTVGuideWindow: Equatable, Sendable {
    static let span: TimeInterval = 3 * 3600
    static let step: TimeInterval = 1800
    /// How far the viewer may page away from now, in hours.
    static let shifts = -2...44

    let start: Date
    var end: Date { start.addingTimeInterval(Self.span) }

    init(start: Date) { self.start = start }

    /// Starts half an hour before the local half-hour that contains `now`,
    /// plus `shift` hours. Offsets such as +05:45 keep local :00/:30 ticks.
    init(now: Date, shift: Int = 0, timeZone: TimeZone = .current) {
        let offset = TimeInterval(timeZone.secondsFromGMT(for: now))
        let local = now.timeIntervalSince1970 + offset
        let floored = (local / Self.step).rounded(.down) * Self.step - offset
        start = Date(timeIntervalSince1970: floored - Self.step + TimeInterval(shift) * 3600)
    }

    func contains(_ date: Date) -> Bool { date >= start && date < end }

    func x(_ date: Date, width: CGFloat) -> CGFloat {
        CGFloat(date.timeIntervalSince(start) / Self.span) * width
    }

    /// Half-hour marks from the start of the window, excluding its end.
    var ticks: [Date] {
        stride(from: 0, to: Self.span, by: Self.step).map { start.addingTimeInterval($0) }
    }

    /// Lays programmes out left to right, clipped to the window. Overlapping
    /// provider entries are trimmed to begin where the previous cell ends.
    func cells(_ programmes: [IPTVProgramme], width: CGFloat) -> [LiveTVGuideCell] {
        var cells: [LiveTVGuideCell] = []
        var edge: CGFloat = 0
        for programme in programmes where programme.stop > start && programme.start < end {
            let left = max(edge, max(0, x(programme.start, width: width)))
            let right = min(width, x(programme.stop, width: width))
            guard right - left >= 1 else { continue }
            cells.append(LiveTVGuideCell(programme: programme, x: left, width: right - left))
            edge = right
        }
        return cells
    }
}

struct LiveTVGuideCell: Equatable, Sendable {
    let programme: IPTVProgramme
    let x: CGFloat
    let width: CGFloat

    func isCurrent(at now: Date) -> Bool { programme.start <= now && now < programme.stop }
}

/// The rows a virtualized list must build: the viewport plus overscan.
struct LiveTVRowWindow: Equatable, Sendable {
    static let overscan = 4

    let first: Int
    let end: Int
    var range: Range<Int> { first..<end }

    init(first: Int, end: Int) { self.first = first; self.end = max(first, end) }

    init(offset: CGFloat, viewport: CGFloat, rowHeight: CGFloat, total: Int) {
        guard total > 0, rowHeight > 0 else { self.init(first: 0, end: 0); return }
        let top = Int((max(0, offset) / rowHeight).rounded(.down))
        let visible = Int((max(0, viewport) / rowHeight).rounded(.up))
        let first = min(max(0, top - Self.overscan), max(0, total - 1))
        self.init(first: first, end: min(total, top + visible + Self.overscan))
    }
}

/// Programme progress for the playing channel: 0 before the start, 1 at the end.
func liveTVProgress(_ programme: IPTVProgramme, at now: Date) -> Double {
    let length = programme.stop.timeIntervalSince(programme.start)
    guard length > 0 else { return 0 }
    return min(1, max(0, now.timeIntervalSince(programme.start) / length))
}
