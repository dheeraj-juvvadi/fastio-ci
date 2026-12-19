import Foundation

// MARK: - Hero style
//
// Classic is the banner Home has always had and stays the default. Gallery is
// the approved poster track (rated 9/10 on Dec 12), opt-in per profile. The
// choice is stored as a plain string so a profile written by a newer build
// with a style this build does not know still decodes, and falls back to
// Classic instead of losing the whole Home document.

enum HomeHeroStyle: String, CaseIterable, Identifiable, Sendable {
    case classic, gallery

    var id: String { rawValue }

    var title: String {
        switch self {
        case .classic: "Classic"
        case .gallery: "Gallery"
        }
    }

    init(storedName: String?) {
        self = storedName.flatMap(HomeHeroStyle.init(rawValue:)) ?? .classic
    }
}

extension HomePreferences {
    var heroStyle: HomeHeroStyle {
        get { HomeHeroStyle(storedName: heroStyleName) }
        set { heroStyleName = newValue == .classic ? nil : newValue.rawValue }
    }
}

/// The title the hero has selected, shared by both styles so switching keeps
/// it. A plain reference rather than published state: the Classic carousel
/// advances every 8 s and must not redraw the rest of Home when it does.
@MainActor
final class HomeHeroSelection {
    var id: String?

    /// The position of the remembered title, if it is still among `ids`.
    func index(in ids: [String]) -> Int? {
        guard let id else { return nil }
        return ids.firstIndex(of: id)
    }
}

// MARK: - Classic edge
//
// The banner's picture drifts slower than the page while scrolling, so its own
// fade moves with it and the hero frame could show as a hard line. This second
// fade is pinned to the hero frame: the art is fully gone exactly where the
// frame ends, whatever the scroll position. Smoothstep, so there is no visible
// band where the fade starts.

enum HomeHeroFade {
    /// Fraction of the hero height where the picture starts to fall away.
    static let start: Double = 0.64
    /// Extra mask area above and to the leading side, so art under the window
    /// chrome and the rail is never cut by the mask's own bounds.
    static let overscan: Double = 240
    static let steps = 10

    struct Stop: Equatable {
        let location: Double
        let opacity: Double
    }

    /// Stops for a mask that is `height + overscan` tall, bottom-aligned with
    /// the hero. Fully opaque through the overscan and the top of the hero.
    static func stops(height: Double, overscan: Double = overscan) -> [Stop] {
        guard height > 0 else { return [Stop(location: 0, opacity: 1), Stop(location: 1, opacity: 0)] }
        let total = height + max(overscan, 0)
        func location(_ fraction: Double) -> Double { (total - height + fraction * height) / total }
        var stops = [Stop(location: 0, opacity: 1), Stop(location: location(start), opacity: 1)]
        for step in 1...steps {
            let t = Double(step) / Double(steps)
            let eased = t * t * (3 - 2 * t)
            stops.append(Stop(location: location(start + (1 - start) * t), opacity: 1 - eased))
        }
        return stops
    }
}

// MARK: - Gallery depth
//
// How a cover sits on the gallery track, from its distance to the centre in
// cover slots (0 = selected, ±1 = neighbours). The front stays flat; the sides
// turn toward the centre, step back and fade into the wash.

enum HomeGalleryDepth {
    static let maxTurn: Double = 34
    static let sideScale: Double = 0.86
    static let farScale: Double = 0.7
    static let minOpacity: Double = 0.32

    struct Effect: Equatable {
        /// Degrees around the vertical axis. Negative for covers left of centre.
        let turn: Double
        let scale: Double
        let opacity: Double
    }

    static func effect(distance raw: Double, reduceMotion: Bool = false) -> Effect {
        let distance = raw.isFinite ? min(max(raw, -4), 4) : 0
        let magnitude = abs(distance)
        let near = min(magnitude, 1)
        let turn = reduceMotion ? 0 : (distance < 0 ? -1 : 1) * near * maxTurn
        let scale = magnitude <= 1
            ? 1 - (1 - sideScale) * magnitude
            : max(farScale, sideScale - (sideScale - farScale) * (magnitude - 1) / 2)
        let opacity = max(minOpacity, 1 - 0.22 * magnitude)
        return Effect(turn: magnitude < 0.001 ? 0 : turn, scale: scale, opacity: opacity)
    }

    /// Cover height for a hero of `height`, leaving room for the title, facts
    /// and actions below the track.
    static func coverHeight(heroHeight: Double) -> Double {
        min(460, max(220, heroHeight - 244))
    }

    static func coverWidth(heroHeight: Double) -> Double { (coverHeight(heroHeight: heroHeight) * 2 / 3).rounded() }

    /// Short lists do not repeat a cover just to fill the opposite edge.
    static func step(from index: Int, by offset: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(index + offset, 0), count - 1)
    }
}

/// Curved poster track. One slot always belongs to one title. On a turn the
/// farthest cover passes around the back at zero opacity. Never interpolate
/// that cover straight across the selected one.
enum GalleryTrack {
    static func index(_ position: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let remainder = position % count
        return remainder < 0 ? remainder + count : remainder
    }

    static func target(from position: Int, by steps: Int, count: Int) -> Int {
        count > 2 ? position + steps : HomeGalleryDepth.step(from: position, by: steps, count: count)
    }

    static func distance(_ raw: Double, count: Int) -> Double {
        guard raw.isFinite, count > 1 else { return 0 }
        guard count > 2 else { return raw }
        let period = Double(count)
        let offset = raw.truncatingRemainder(dividingBy: period)
        if offset >= period / 2 { return offset - period }
        if offset < -period / 2 { return offset + period }
        return offset
    }

    struct Pose: Equatable {
        let x: Double
        let opacity: Double
        let scale: Double
        let turn: Double
    }

    static func pose(offset: Double, count: Int, reduceMotion: Bool = false) -> Pose {
        let d = distance(offset, count: count)
        let a = abs(d)
        let sign = d < 0 ? -1.0 : 1.0
        let offset = min(a, 1) * 0.944 + min(max(0, a - 1), 1) * 0.69 + max(0, a - 2) * 0.545
        let depth = HomeGalleryDepth.effect(distance: d, reduceMotion: reduceMotion)
        let fade = count < 3 ? 1 : min(1, max(0, (Double(count) / 2 - a) * 2))
        return Pose(x: sign * offset, opacity: depth.opacity * fade, scale: depth.scale, turn: depth.turn)
    }

    static func release(translation: Double, predicted: Double, pitch: Double) -> Int {
        guard pitch.isFinite, pitch > 0, translation.isFinite, predicted.isFinite else { return 0 }
        let delta = -translation / pitch
        let projection = -predicted / pitch
        let advance = min(3, max(-3, delta + min(0.75, max(-0.75, projection - delta))))
        if abs(advance) > 0.23 && abs(advance) < 1 { return advance < 0 ? -1 : 1 }
        return Int(advance.rounded())
    }
}

// MARK: - Play label progress shared by both hero styles

enum HomeHeroProgress {
    /// §3 progress: movies use their single entry; series use the latest
    /// episode and, when it is finished, the next episode in the catalog.
    static func progress(for item: MediaItem, entries all: [WatchHistoryEntry]) -> PlayProgress {
        let isSeries = item.type == .series || item.type == .tv
        let entries = all.filter { $0.itemID == item.id }
        guard let latest = entries.max(by: { $0.updatedAt < $1.updatedAt }) else {
            return isSeries ? PlayProgress() : PlayProgress(runtimeMinutes: runtimeMinutes(from: item.runtime))
        }
        let duration = latest.durationSeconds
        let position = latest.positionSeconds
        let ratio: Double? = duration > 0
            ? min(max(position / duration, 0), 1)
            : latest.remoteProgressPercent.map { min(max($0 / 100, 0), 1) }
        let finished = latest.watched || (ratio ?? 0) >= 0.9
        let minutesLeft = duration > 0
            ? Int((max(duration - position, 0) / 60).rounded())
            : nil

        if isSeries {
            if finished {
                let next = nextEpisode(after: latest, in: item)
                return PlayProgress(
                    lastEpisodeFinished: true,
                    nextSeason: next?.season,
                    nextEpisode: next?.episode
                )
            }
            return PlayProgress(
                season: latest.season ?? 1,
                episode: latest.episode ?? 1,
                minutesLeft: minutesLeft,
                fraction: ratio
            )
        }
        return PlayProgress(
            runtimeMinutes: runtimeMinutes(from: item.runtime),
            minutesLeft: finished ? nil : minutesLeft,
            fraction: finished ? nil : ratio
        )
    }

    static func nextEpisode(after entry: WatchHistoryEntry, in item: MediaItem) -> Video? {
        guard let season = entry.season, let episode = entry.episode else { return nil }
        return (item.videos ?? [])
            .filter { video in
                guard let s = video.season, let e = video.episode else { return false }
                return s > season || (s == season && e > episode)
            }
            .sorted { lhs, rhs in
                let ls = lhs.season ?? 0, rs = rhs.season ?? 0
                return ls == rs ? (lhs.episode ?? 0) < (rhs.episode ?? 0) : ls < rs
            }
            .first
    }
}
