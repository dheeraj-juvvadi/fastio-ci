import SwiftUI

/// One calculation drives the rendered columns, loading slots, empty outlines
/// and keyboard stride. An adaptive GridItem can round to a different stride.
struct LibraryWallLayout: Equatable {
    let count: Int
    let cardWidth: CGFloat
    let gap: CGFloat

    init(width: CGFloat, preferredWidth: CGFloat = 166) {
        let width = max(1, width)
        gap = width < 500 ? 12 : 18
        let target = min(210, max(166, preferredWidth))
        count = max(1, Int(((width + gap) / (target + gap)).rounded()))
        cardWidth = (width - CGFloat(count - 1) * gap) / CGFloat(count)
    }

    /// PosterGridSizing.kt. Keep the same count in the rendered wall and
    /// its keyboard index. Additional columns appear only beyond 16:9.
    init(desktop viewport: CGSize, scale: CGFloat, preferredWidth: CGFloat) {
        let w = max(1, min(16384, viewport.width)) / scale
        let h = max(1, viewport.height) / scale
        func columns(_ width: CGFloat) -> Int {
            if width >= 1400 { return 7 }
            if width >= 1200 { return 6 }
            if width >= 1000 { return 5 }
            if width >= 840 { return 4 }
            return 3
        }
        let progress = min(1, max(0, (w / h - 16 / 9) / (16 / 9)))
        let reference = min(w, h * 16 / 9)
        let countAtReference = CGFloat(columns(reference))
        let widthAtReference = (max(0, reference - 32) - 12 * (countAtReference - 1)) / countAtReference
        let desired = (min(196, max(72, preferredWidth)) * 1.4).rounded()
        let target = widthAtReference + (desired - widthAtReference) * progress
        let available = max(1, w - 32)
        let responsive = Int(((available + 12) / max(12, target + 12)).rounded())
        count = progress > 0 ? max(columns(w), responsive) : columns(w)
        gap = 12 * scale
        cardWidth = max(1, (available * scale - CGFloat(count - 1) * gap) / CGFloat(count))
    }

    var columns: [GridItem] { Array(repeating: GridItem(.fixed(cardWidth), spacing: gap), count: count) }

    func destination(from index: Int, direction: MoveCommandDirection, total: Int) -> Int? {
        guard (0..<total).contains(index) else { return nil }
        switch direction {
        case .left: return index > 0 ? index - 1 : nil
        case .right: return index + 1 < total ? index + 1 : nil
        case .up: return index >= count ? index - count : nil
        case .down:
            guard (index / count + 1) * count < total else { return nil }
            return min(index + count, total - 1)
        @unknown default: return nil
        }
    }
}

/// Index the active profile once per history change. A complete episode does
/// not hide a different episode in progress. The Home rail's 20-title limit
/// does not apply to the library.
struct LibraryPlaybackIndex {
    private(set) var resumable: [String: WatchHistoryEntry] = [:]
    private(set) var latest: [String: Date] = [:]
    private var completed = Set<String>()
    private var lastEpisode: [String: WatchHistoryEntry] = [:]
    private var finishedEpisodes = Set<String>()
    private var watchedOverrides: [String: Bool]
    private var remoteWatched: Set<String>

    init(entries: [WatchHistoryEntry] = [], watched: [WatchedItem] = [],
         overrides: [String: Bool] = [:], remoteWatched: Set<String> = [],
         preferences: HomePreferences = HomePreferences()) {
        self.watchedOverrides = overrides
        self.remoteWatched = remoteWatched
        for row in watched {
            let key = Self.key(row.itemID, row.type)
            completed.insert(key)
            latest[key] = max(latest[key] ?? .distantPast, row.markedAt)
        }
        for entry in entries {
            let key = Self.key(entry.itemID, entry.mediaType)
            latest[key] = max(latest[key] ?? .distantPast, entry.updatedAt)
            if entry.isEffectivelyCompleted {
                completed.insert(key)
                guard let season = entry.season, let episode = entry.episode else { continue }
                finishedEpisodes.insert("\(key):\(season):\(episode)")
                if let previous = lastEpisode[key] {
                    if preferences.upNextFromFurthest {
                        guard (entry.season ?? 0, entry.episode ?? 0) > (previous.season ?? 0, previous.episode ?? 0) else { continue }
                    } else if entry.updatedAt <= previous.updatedAt { continue }
                }
                lastEpisode[key] = entry
            } else if entry.progress > 0, !preferences.isDismissed(entry),
                      entry.updatedAt > (resumable[key]?.updatedAt ?? .distantPast) {
                resumable[key] = entry
            }
        }
    }

    static func key(_ id: String, _ type: String) -> String {
        let canonical: String
        switch type.lowercased() {
        case "series", "tv", "anime", "show", "tvshow": canonical = "series"
        case "movie", "film": canonical = "movie"
        default: canonical = type.lowercased()
        }
        return "\(canonical):\(id)"
    }

    func resume(_ item: MediaItem) -> WatchHistoryEntry? {
        guard watchedOverrides["\(item.type.rawValue):\(item.id)"] != true else { return nil }
        return resumable[Self.key(item.id, item.type.rawValue)]
    }

    func isWatched(_ item: LibraryItem) -> Bool {
        if let override = watchedOverrides[item.displayKey] { return override }
        let key = Self.key(item.id, item.type)
        return resumable[key] == nil && (completed.contains(key) || remoteWatched.contains(item.displayKey))
    }

    func caption(for item: MediaItem, metadata: MediaItem?, saved: Bool,
                 now: Date = Date(), calendar: Calendar = .current) -> String {
        let key = Self.key(item.id, item.type.rawValue)
        let displayKey = "\(item.type.rawValue):\(item.id)"
        if let entry = resume(item) {
            let minutes = max(0, (entry.durationSeconds - entry.positionSeconds) / 60)
            let time = minutes.isFinite && minutes > 0 && minutes < 1_000_000
                ? formatMinutes(max(1, Int(minutes.rounded()))) : nil
            if let season = entry.season, let episode = entry.episode {
                let left = time.map { "\($0) left" } ?? "\(entry.percent)%"
                return "S\(season) E\(episode) · \(left)"
            }
            return joined(["\(entry.percent)%", time]) ?? "\(entry.percent)%"
        }
        if watchedOverrides[displayKey] == true { return "Watched" }
        if watchedOverrides[displayKey] != false,
           let entry = lastEpisode[key],
           let next = WatchHistory.nextEpisode(in: metadata?.videos ?? item.videos ?? [],
                                               season: entry.season, episode: entry.episode),
           let season = next.season, let episode = next.episode,
           !finishedEpisodes.contains("\(key):\(season):\(episode)") {
            let nextVideo = (metadata?.videos ?? item.videos)?.first { $0.season == season && $0.episode == episode }
            if let date = LibraryReleaseDates.parse(nextVideo?.released, calendar: calendar), date > now {
                return "Airs \(date.formatted(.dateTime.month(.abbreviated).day()))"
            }
            return "S\(season) E\(episode) next"
        }
        if watchedOverrides[displayKey] != false && (completed.contains(key) || remoteWatched.contains(displayKey)) {
            return "Watched"
        }
        if saved { return "Watchlist" }
        return joined([libraryDisplayTitle(item.type.rawValue), item.year.map(String.init)]) ?? "Library"
    }
}

struct LibraryWallFilter: View {
    let filter: LibraryQuickFilter
    let selected: Bool
    let action: () -> Void
    @FocusState private var focused: Bool
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Text(filter.rawValue).jbs(13, .regular)
                .foregroundStyle(selected ? Theme.canvas : hovered ? Theme.ink : Theme.ink2)
                .padding(.horizontal, 13)
                .frame(height: 30)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .background(selected ? Theme.ink : hovered ? Theme.fill : Color.clear, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.fill2, lineWidth: 1))
        .onHover { hovered = $0 }
        .focused($focused)
        .focusEffectDisabled()
        .fFocusRing(Capsule(), isFocused: focused)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct LibraryWallEmpty: View {
    let layout: LibraryWallLayout
    let onSearch: () -> Void
    let onHome: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            LazyVGrid(columns: layout.columns, alignment: .leading, spacing: layout.gap) {
                ForEach(0..<layout.count, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: Radius.artwork)
                        .strokeBorder(Theme.fill2, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        .aspectRatio(2.0 / 3.0, contentMode: .fit)
                }
            }
            .accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { message; actions }.fixedSize()
                VStack(alignment: .leading, spacing: 12) { message; actions }
            }
        }
    }

    private var message: some View {
        Text("Save a title and it shows up here.").jbs(14, .regular).foregroundStyle(Theme.ink2)
    }

    private var actions: some View {
        HStack(spacing: 8) {
            PillButton(title: "Search  ⌘K", height: 32, accessibilityTitle: "Search for a title", action: onSearch)
            PillButton(title: "Browse Home", height: 32, action: onHome)
        }
    }
}

extension LibraryPlaybackIndex {
    func filtered(_ candidates: [LibraryItem], quick: LibraryQuickFilter, type: String? = nil,
                  filters: LibraryFilters = LibraryFilters(), hidden: Set<String> = []) -> [LibraryItem] {
        var seen = Set<String>()
        return candidates.filter { item in
            guard !hidden.contains(item.displayKey),
                  type == nil || item.type == type,
                  filters.includes(item, isWatched: isWatched(item)),
                  seen.insert(Self.key(item.id, item.type)).inserted else { return false }
            switch quick {
            case .all: return true
            case .movies: return watchedTypeAliases("movie").contains(item.type.lowercased())
            case .series: return watchedTypeAliases("series").contains(item.type.lowercased())
            case .progress: return resume(item.mediaItem) != nil
            case .watched: return isWatched(item)
            }
        }
    }
}
