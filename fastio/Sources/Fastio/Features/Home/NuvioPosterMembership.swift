// Nuvio Desktop 0.1.44-beta, GPL-3.0. Adapted by Fastio, 2026-12-21.
// See fastio/Notices/NuvioDesktop. PosterActionSheet.kt and WatchingState.kt.
import Combine
import SwiftUI

enum NuvioPosterMarker: Equatable, Sendable {
    case watched, library
    var title: String { self == .watched ? "Watched" : "In library" }
    var symbol: String { self == .watched ? "checkmark" : "bookmark.fill" }
}

/// Immutable lookup for both the AppKit shelf and SwiftUI grids. Never scan
/// watch progress, library items or cached episode lists while laying out cards.
final class NuvioPosterIndex: Equatable, Sendable {
    let profile: UUID?
    private let watched: Set<String>
    private let saved: Set<String>
    let candidates: [NuvioPremiereCandidate]

    static func == (lhs: NuvioPosterIndex, rhs: NuvioPosterIndex) -> Bool {
        lhs === rhs || (lhs.profile == rhs.profile && lhs.watched == rhs.watched &&
            lhs.saved == rhs.saved && lhs.candidates == rhs.candidates)
    }

    private static func key(_ type: String, _ id: String) -> String {
        let kind: String
        switch type.lowercased() {
        case "series", "show", "tv", "tvshow", "anime": kind = "series"
        case "movie", "film": kind = "movie"
        default: kind = type.lowercased()
        }
        return kind + ":" + id
    }

    init(profile: UUID?, library: [LibraryItem], marks: [WatchedItem], entries: [WatchHistoryEntry],
         series: [String: MediaItem]) {
        self.profile = profile
        candidates = NuvioPremiereCandidate.candidates(library: library, watched: marks, history: entries,
                                                       metadata: series, year: Calendar.current.component(.year, from: Date()))
        saved = Set(library.map { Self.key($0.type, $0.id) })
        var completed = Set<String>()
        var episodes: [String: Set<String>] = [:]
        func add(_ type: String, _ id: String, _ season: Int?, _ episode: Int?) {
            let key = Self.key(type, id)
            if let season, let episode {
                if series[id] != nil { episodes[id, default: []].insert("\(season):\(episode)") }
            } else {
                completed.insert(key)
            }
        }
        for item in marks { add(item.type, item.itemID, item.season, item.episode) }
        for entry in entries where entry.isEffectivelyCompleted {
            add(entry.mediaType, entry.itemID, entry.season, entry.episode)
        }
        for (id, seen) in episodes {
            guard let videos = series[id]?.videos else { continue }
            var hasEpisodes = false
            let complete = videos.allSatisfy { video in
                guard let season = video.season, season > 0, let episode = video.episode else { return true }
                hasEpisodes = true
                return seen.contains("\(season):\(episode)")
            }
            if complete && hasEpisodes { completed.insert(Self.key("series", id)) }
        }
        watched = completed
    }

    func marker(for item: MediaItem, showLibrary: Bool) -> NuvioPosterMarker? {
        let key = Self.key(item.type.rawValue, item.id)
        if watched.contains(key) { return .watched }
        return showLibrary && saved.contains(key) ? .library : nil
    }
}

@MainActor @Observable final class NuvioPosterMembership {
    static let shared = NuvioPosterMembership()
    @ObservationIgnored private var changes: AnyCancellable?
    @ObservationIgnored private var windows: [UUID: ArtworkPhase] = [:]
    private var current: NuvioPosterIndex?

    var index: NuvioPosterIndex? {
        guard current?.profile == Settings.shared.activeProfileID else { return nil }
        return current
    }

    private init() {}

    func update(window: UUID, phase: ArtworkPhase) {
        if phase == .released { windows.removeValue(forKey: window) }
        else { windows[window] = phase }
        guard windows.values.contains(.active) else {
            changes?.cancel()
            changes = nil
            if windows.isEmpty && current != nil { current = nil }
            return
        }
        guard changes == nil else { return }
        let queue = DispatchQueue(label: "com.fastio.nuvio.poster-membership", qos: .utility)
        changes = Publishers.CombineLatest4(LibraryStore.shared.$items, WatchedStore.shared.$items,
                                              WatchHistory.shared.$entries, Settings.shared.$activeProfileID)
            .receive(on: DispatchQueue.main)
            .map { library, marks, entries, profile in
                (library, marks, entries, profile, Settings.shared.home.seriesMetadata)
            }
            .debounce(for: .milliseconds(60), scheduler: queue)
            .map { @Sendable input in
                NuvioPosterIndex(profile: input.3, library: input.0, marks: input.1, entries: input.2, series: input.4)
            }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] index in
                guard let self, self.windows.values.contains(.active),
                      index.profile == Settings.shared.activeProfileID else { return }
                self.current = index
            }
    }
}

/// Stop observing library and progress while no visible window presents a
/// poster surface. A covered search keeps its current immutable lookup only.
struct NuvioMembershipHost: View {
    let enabled: Bool
    @State private var window = UUID()

    var body: some View {
        let phase: ArtworkPhase = enabled ? ArtworkVisibility.shared.phase : .released
        Color.clear.frame(width: 0, height: 0)
            .allowsHitTesting(false).accessibilityHidden(true)
            .onChange(of: phase, initial: true) { _, next in
                NuvioPosterMembership.shared.update(window: window, phase: next)
            }
            .onDisappear { NuvioPosterMembership.shared.update(window: window, phase: .released) }
    }
}

struct NuvioPosterBadge: View {
    let item: MediaItem
    let showLibrary: Bool
    let scale: CGFloat
    @Environment(\.artworkIsVisible) private var selected
    @Environment(\.screenIsActive) private var active
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        let badge = (selected ?? active)
            ? NuvioPosterMembership.shared.index?.marker(for: item, showLibrary: showLibrary) : nil
        Group {
            if let badge {
                Image(systemName: badge.symbol).font(.system(size: 10 * scale, weight: .bold))
                    .foregroundStyle(Theme.palette.onSecondary)
                    .frame(width: 20 * scale, height: 20 * scale).background(Theme.accentFill, in: Circle())
                    .padding(6 * scale).accessibilityLabel(badge.title)
                    .transition(.opacity)
            }
        }
        .animation(NuvioDesktop.tween(220, reduced: reduced), value: badge)
        .allowsHitTesting(false)
    }
}
