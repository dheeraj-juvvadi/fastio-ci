import Foundation

/// The copy shown on Home's ticket-style Play button. Pure data: the hero reads
/// watch history once and this decides the words, so the rule is testable.
struct PlayProgress: Equatable, Sendable {
    var season: Int?
    var episode: Int?
    var runtimeMinutes: Int?
    var minutesLeft: Int?
    var fraction: Double?
    var lastEpisodeFinished = false
    var nextSeason: Int?
    var nextEpisode: Int?

    var hasStarted: Bool {
        lastEpisodeFinished == false && ((fraction ?? 0) > 0 || (minutesLeft ?? 0) > 0)
    }
}

struct PlayLabelValue: Equatable, Sendable {
    var title: String
    var subtitle: String?
    var fraction: Double?
}

/// docs/design/home-v2.md §3 "What the label says".
func playLabel(for item: MediaItem, progress: PlayProgress?) -> PlayLabelValue {
    let runtime = progress?.runtimeMinutes ?? runtimeMinutes(from: item.runtime)
    let isSeries = item.type == .series || item.type == .tv

    if isSeries {
        if progress?.lastEpisodeFinished == true {
            let next = seriesPosition(season: progress?.nextSeason, episode: progress?.nextEpisode)
            return PlayLabelValue(title: "Play next", subtitle: next, fraction: nil)
        }
        let position = seriesPosition(season: progress?.season ?? 1, episode: progress?.episode ?? 1)
        if progress?.hasStarted == true {
            let left = durationLeft(progress?.minutesLeft)
            return PlayLabelValue(
                title: "Resume",
                subtitle: joined([position, left]),
                fraction: progress?.fraction
            )
        }
        return PlayLabelValue(title: "Play", subtitle: position, fraction: nil)
    }

    if progress?.hasStarted == true {
        return PlayLabelValue(
            title: "Resume",
            subtitle: durationLeft(progress?.minutesLeft),
            fraction: progress?.fraction
        )
    }
    let kind = "Movie"
    let length = runtime.map(formatMinutes)
    return PlayLabelValue(title: "Play", subtitle: joined([kind, length]), fraction: nil)
}

private func seriesPosition(season: Int?, episode: Int?) -> String? {
    guard let season, let episode else { return nil }
    return "S\(season) · E\(episode)"
}

/// "1h 12m left", or "23 min left" under an hour. Nil when unknown.
func durationLeft(_ minutes: Int?) -> String? {
    guard let minutes, minutes > 0 else { return nil }
    if minutes < 60 { return "\(minutes) min left" }
    return "\(minutes / 60)h \(minutes % 60)m left"
}

/// "2h 25m", or "45m".
func formatMinutes(_ minutes: Int) -> String {
    if minutes < 60 { return "\(minutes)m" }
    let remainder = minutes % 60
    return remainder == 0 ? "\(minutes / 60)h" : "\(minutes / 60)h \(remainder)m"
}

/// Parse the addon runtime field ("145", "145 min", "2h 25m").
func runtimeMinutes(from value: String?) -> Int? {
    guard let value else { return nil }
    let text = value.lowercased()
    if let hours = firstInt(in: text, before: "h"), text.contains("h") {
        let minutes = firstInt(in: text, before: "m").map { $0 < 60 ? $0 : 0 } ?? 0
        return hours * 60 + minutes
    }
    if let minutes = firstInt(in: text, before: "m") { return minutes }
    return Int(text.trimmingCharacters(in: .whitespaces))
}

private func firstInt(in text: String, before marker: Character) -> Int? {
    guard let markerIndex = text.firstIndex(of: marker) else { return nil }
    let head = text[text.startIndex..<markerIndex]
    let digits = head.split(whereSeparator: { !$0.isNumber }).last
    guard let digits, let value = Int(digits) else { return nil }
    return value
}

/// Joins the parts that exist; never leaves a dangling separator.
func joined(_ parts: [String?]) -> String? {
    let present = parts.compactMap { $0 }.filter { !$0.isEmpty }
    return present.isEmpty ? nil : present.joined(separator: " · ")
}
