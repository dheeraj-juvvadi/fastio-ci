import Foundation

/// Luma statistics for one decoded keyframe (64×36 grey), from mpv's lavfi
/// `signalstats` + `metadata=print` output. Only keyframes are decoded.
struct KeyframeStat: Codable, Equatable, Sendable {
    var time: Double
    var yavg: Double
    var ymax: Double
    var ydif: Double

    var isBlack: Bool { ymax < 32 }
    /// Bright text on a dark card: dark on average, but with bright strokes.
    var isTextHeavy: Bool { yavg < 45 && ymax > 170 }
    /// A static dark card that barely changes between keyframes.
    var isStillDark: Bool { ydif < 1.5 && yavg < 60 }
    var isCreditLike: Bool { isBlack || isTextHeavy || isStillDark }
}

enum KeyframeSignals {
    /// Parses `frame:N pts:P pts_time:T` blocks followed by `lavfi.signalstats.KEY=V` lines.
    static func parse(_ text: String, offset: Double = 0) -> [KeyframeStat] {
        var out: [KeyframeStat] = []
        var current: KeyframeStat?
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("frame:") {
                if let current { out.append(current) }
                current = nil
                if let range = line.range(of: "pts_time:"),
                   let t = Double(line[range.upperBound...].split(separator: " ").first ?? ""), t.isFinite {
                    current = KeyframeStat(time: t + offset, yavg: -1, ymax: -1, ydif: 0)
                }
            } else if current != nil, let eq = line.firstIndex(of: "="),
                      let value = Double(line[line.index(after: eq)...]), value.isFinite {
                switch line[..<eq] {
                case "lavfi.signalstats.YAVG": current?.yavg = value
                case "lavfi.signalstats.YMAX": current?.ymax = value
                case "lavfi.signalstats.YDIF": current?.ydif = value
                default: break
                }
            }
        }
        if let current { out.append(current) }
        return out.filter { $0.yavg >= 0 && $0.ymax >= 0 }.sorted { $0.time < $1.time }
    }
}
