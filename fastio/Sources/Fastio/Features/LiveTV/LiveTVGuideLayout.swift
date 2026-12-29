import CoreGraphics
import Foundation

/// The document can be millions of points tall. Only the parent's proposed
/// space determines how many channel rows are materialized at any time.
struct LiveTVGuideViewport: Equatable {
    static let rulerHeight: CGFloat = 32
    let width: CGFloat
    let height: CGFloat
    let rowsHeight: CGFloat

    init(pane: CGSize, hasGuide: Bool) {
        width = pane.width.isFinite ? max(0, pane.width.rounded(.down)) : 0
        height = pane.height.isFinite ? max(0, pane.height.rounded(.down)) : 0
        rowsHeight = max(0, height - (hasGuide ? Self.rulerHeight + 1 : 0))
    }
}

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
        let hours = min(Self.shifts.upperBound, max(Self.shifts.lowerBound, shift))
        start = Date(timeIntervalSince1970: floored - Self.step + TimeInterval(hours) * 3600)
    }

    func contains(_ date: Date) -> Bool { date >= start && date < end }

    func x(_ date: Date, width: CGFloat) -> CGFloat {
        guard width.isFinite, width > 0 else { return 0 }
        return CGFloat(date.timeIntervalSince(start) / Self.span) * width
    }

    /// Half-hour marks from the start of the window, excluding its end.
    var ticks: [Date] {
        stride(from: 0, to: Self.span, by: Self.step).map { start.addingTimeInterval($0) }
    }

    /// Lays programmes out left to right, clipped to the window. Overlapping
    /// provider entries are trimmed to begin where the previous cell ends.
    func cells(_ programmes: [IPTVProgramme], width: CGFloat) -> [LiveTVGuideCell] {
        guard width.isFinite, width > 0 else { return [] }
        var cells: [LiveTVGuideCell] = []
        var edge: CGFloat = 0
        for programme in programmes where programme.stop > start && programme.start < end {
            let left = max(edge, max(0, x(programme.start, width: width)))
            let right = min(width, x(programme.stop, width: width))
            guard right - left >= 1 else { continue }
            let previousStop = cells.last?.programme.stop
            cells.append(LiveTVGuideCell(programme: programme, x: left, width: right - left,
                                         previousStop: previousStop))
            edge = right
        }
        return cells
    }
}

struct LiveTVGuideCell: Equatable, Sendable {
    let programme: IPTVProgramme
    let x: CGFloat
    let width: CGFloat
    var previousStop: Date? = nil

    func isCurrent(at now: Date) -> Bool {
        programme.start <= now && now < programme.stop && (previousStop.map { $0 <= now } ?? true)
    }

    /// With a fixed window the programme changes colour at its start and
    /// stop. Only a playing channel also needs the progress stripe repainted.
    func changesAppearance(from previous: Date, to now: Date, playing: Bool,
                           window: LiveTVGuideWindow, timeline: CGFloat) -> Bool {
        let live = isCurrent(at: now)
        if live != isCurrent(at: previous) || (programme.stop <= now) != (programme.stop <= previous) {
            return true
        }
        guard playing && live else { return false }
        return progressWidth(nowX: window.x(previous, width: timeline)) !=
            progressWidth(nowX: window.x(now, width: timeline))
    }

    /// Leave 2 pt on either side of a programme, even at the window edges.
    var frame: CGRect { CGRect(x: x + 2, y: 4, width: max(0, width - 4), height: 36) }

    func progressWidth(nowX: CGFloat) -> CGFloat {
        min(frame.width, max(0, nowX.rounded() - frame.minX))
    }

    /// Reserve room for the entire start time before truncating a long title.
    func titleFrame(size: CGSize, timeWidth: CGFloat?) -> CGRect {
        let available = max(0, frame.width - 20 - (timeWidth.map { $0 + 8 } ?? 0))
        return CGRect(x: frame.minX + 10, y: frame.midY - size.height / 2,
                      width: min(available, size.width.rounded(.up)), height: size.height)
    }
}

/// Position the localized clock first, then admit half-hour labels from
/// left to right. Only the label shifts at a viewport edge, never the line.
struct LiveTVRulerLayout {
    static let spacing: CGFloat = 12
    let width: CGFloat
    let now: ClosedRange<CGFloat>?
    private var nextX: CGFloat = 0

    init(width: CGFloat, nowX: CGFloat?, nowWidth: CGFloat) {
        self.width = width.isFinite ? max(0, width) : 0
        guard let x = nowX, x.isFinite, nowWidth.isFinite, nowWidth > 0, nowWidth <= self.width else {
            now = nil
            return
        }
        let left = max(0, min(self.width - nowWidth, x - nowWidth / 2))
        now = left...(left + nowWidth)
    }

    mutating func placeTick(at x: CGFloat, labelWidth: CGFloat) -> Bool {
        let end = x + labelWidth
        guard x.isFinite, labelWidth.isFinite, labelWidth > 0, x >= nextX, end <= width else { return false }
        if let now, x < now.upperBound + Self.spacing, end + Self.spacing > now.lowerBound { return false }
        nextX = end + Self.spacing
        return true
    }
}

/// The rows a virtualized list must build: the viewport plus overscan.
struct LiveTVRowWindow: Equatable, Sendable {
    static let overscan = 4

    let first: Int
    let end: Int
    var range: Range<Int> { first..<end }

    init(first: Int, end: Int) { self.first = first; self.end = max(first, end) }

    init(offset: CGFloat, viewport: CGFloat, rowHeight: CGFloat, total: Int) {
        guard total > 0, rowHeight.isFinite, rowHeight > 0, offset.isFinite, viewport.isFinite else {
            self.init(first: 0, end: 0)
            return
        }
        guard let top = Int(exactly: (max(0, offset) / rowHeight).rounded(.down)), top < total else {
            self.init(first: total - 1, end: total)
            return
        }
        let visible = Int(exactly: (max(0, viewport) / rowHeight).rounded(.up)) ?? total
        let first = min(max(0, top - Self.overscan), max(0, total - 1))
        let end = top + min(visible, total - top)
        self.init(first: first, end: end + min(Self.overscan, total - end))
    }
}

/// Programme progress for the playing channel: 0 before the start, 1 at the end.
func liveTVProgress(_ programme: IPTVProgramme, at now: Date) -> Double {
    let length = programme.stop.timeIntervalSince(programme.start)
    guard length > 0 else { return 0 }
    return min(1, max(0, now.timeIntervalSince(programme.start) / length))
}
