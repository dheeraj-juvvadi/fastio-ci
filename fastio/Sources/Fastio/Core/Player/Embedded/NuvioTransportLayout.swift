import Foundation

/// One point-space layout for both SwiftUI and the AppKit hit-test gate.
/// Reserve the clock, mute and level before choosing the direct commands.
struct NuvioTransportLayout: Equatable {
    let direct: [NuvioPlayerAction]
    let overflow: [NuvioPlayerAction]
    let edge: CGFloat
    let spacing: CGFloat
    let labelWidth: CGFloat
    let clockWidth: CGFloat
    let clockGap: CGFloat
    let volumeWidth: CGFloat
    let volumeButton: CGFloat
    let groupGap: CGFloat
    let padding: CGFloat
    let frames: [NuvioPlayerAction: CGRect]

    var labelsVisible: Bool { labelWidth > edge }

    static func volume(at x: CGFloat, width: CGFloat) -> Double {
        let fraction = (x - 6) / max(1, width - 12)
        return Double(min(1, max(0, fraction))) * 200
    }

    private static let desktop: [NuvioPlayerAction] = [
        .playPause, .backward, .forward, .next, .sizing, .speed, .subtitles,
        .audio, .sources, .episodes, .chapters, .info
    ]
    private static let priority: [NuvioPlayerAction] = [
        .playPause, .subtitles, .audio, .speed, .sizing, .next, .sources,
        .episodes, .chapters, .info, .backward, .forward
    ]

    init(metrics m: NuvioPlayerMetrics, actions: [NuvioPlayerAction], longClock: Bool) {
        let width = m.viewport.width
        let tiny = width < 540
        let compact = m.compact
        let clock: CGFloat = longClock ? (tiny ? 106 : compact ? 114 : width < 980 ? 138 : 174)
                                      : (compact ? 82 : width < 980 ? 102 : 118)
        clockGap = tiny ? 6 : compact ? 13 : width < 980 ? 10 : 18
        volumeButton = tiny ? 34 : width < 980 ? 42 : 48
        groupGap = tiny ? 6 : compact ? 10 : 12
        padding = compact ? 4 : 0
        edge = m.icon + 2 * m.sidePadding
        let gaps = clockGap + volumeButton + 3 + groupGap + 2 * padding
        clockWidth = min(clock, max(0, m.railWidth - gaps - 2 * edge - 24))
        let reserved = clockWidth + gaps
        volumeWidth = max(24, min(m.volumeWidth, m.railWidth - reserved - 2 * edge))
        let available = max(0, m.railWidth - reserved - volumeWidth)
        let primary = Self.priority.filter { actions.contains($0) }
        let count: Int
        if compact && !tiny {
            spacing = 2
            count = min(5, primary.count, max(1, Int((available - edge) / (58 + spacing))))
            labelWidth = min(78, max(edge, floor((available - edge) / CGFloat(max(1, count))) - spacing))
        } else {
            let capacity = min(primary.count, max(1, Int((available - edge) / (edge + 2))))
            // Keep the paired ten-second commands together across a resize.
            if capacity > 1, capacity < primary.count, primary[capacity - 1] == .backward, primary[capacity] == .forward {
                count = capacity - 1
            } else {
                count = capacity
            }
            labelWidth = edge
            let room = available - edge * CGFloat(count + 1)
            spacing = max(0, min(m.centerOffset - edge, floor(room / CGFloat(max(1, count)))))
        }
        let shown = Set(primary.prefix(count))
        direct = Self.desktop.filter { shown.contains($0) }
        overflow = actions.filter { !shown.contains($0) }

        let midY = m.viewport.height - m.bottom - m.barHeight / 2
        var frames: [NuvioPlayerAction: CGRect] = [:]
        var x = m.inset + padding
        let buttonHeight = labelWidth > edge ? m.barHeight : edge
        for action in direct {
            frames[action] = CGRect(x: x, y: midY - buttonHeight / 2, width: labelWidth, height: buttonHeight)
            x += labelWidth + spacing
        }
        frames[.more] = CGRect(x: x, y: midY - edge / 2, width: edge, height: edge)
        frames[.runtime] = CGRect(x: x + edge + clockGap, y: midY - edge / 2, width: clockWidth, height: edge)
        let sliderX = m.viewport.width - m.inset - padding - volumeWidth
        frames[.mute] = CGRect(x: sliderX - 3 - volumeButton, y: midY - volumeButton / 2,
                               width: volumeButton, height: volumeButton)
        frames[.volume] = CGRect(x: sliderX, y: midY - volumeButton / 2, width: volumeWidth, height: volumeButton)
        self.frames = frames
    }

    var requiredWidth: CGFloat {
        let actionsWidth = CGFloat(direct.count) * (labelWidth + spacing) + edge + 2 * padding
        let volume = volumeButton + 3 + volumeWidth
        return actionsWidth + groupGap + volume + clockGap + clockWidth
    }
}
