import SwiftUI

/// Geometry is known on the first layout pass, including the space reserved for
/// an automatic Sources offer. The page never animates its width or text layout.
struct DetailLayout: Equatable {
    let viewport: CGSize
    let series: Bool
    let reservePanel: Bool
    var desktopScale: CGFloat? = nil

    // At the 1,024 pt minimum window the expanded rail can leave 876 pt.
    // Keep 452 pt for the 256 pt split, 12 pt gap and 184 pt icon group.
    var docksPanel: Bool { viewport.width >= 874 }
    var panelSpace: CGFloat { docksPanel && reservePanel ? Self.pickerWidth(in: viewport.width) + 16 : 0 }
    var leading: CGFloat {
        if let desktopScale { return NuvioHeroLayout.inset(viewport.width / desktopScale) * desktopScale }
        return viewport.width < 1100 ? 24 : 32
    }
    var trailing: CGFloat { desktopScale != nil ? leading : (viewport.width < 1100 ? 30 : 40) }
    var copyWidth: CGFloat { max(1, viewport.width - panelSpace - leading - trailing) }
    var heroHeight: CGFloat {
        desktopScale.map { 660 * $0 } ?? min(series ? 520 : 664, max(400, viewport.height - 110))
    }
    var columns: Int { max(2, min(panelSpace > 0 ? 6 : 9, Int((copyWidth + 16) / 116))) }

    static func pickerWidth(in container: CGFloat) -> CGFloat {
        if container < 400 { return max(0, container - 32) }
        if container < 1150 { return 352 }
        if container < 1340 { return 400 }
        return 464
    }
}

/// Selection, source lookup and the episode horizon consume one revision.
/// Build it on a worker so neither scrolling nor source updates sort a season.
struct DetailEpisodeData: Sendable, Equatable {
    var groups: [SeasonGroup] = []
    var groupIndex: [Int: Int] = [:]
    var snapshot = DetailEpisodeSnapshot()
    var seasonCount = 0
    var episodeCount = 0
    var earliestUnwatchedSeason: Int?

    init() {}

    init(item: MediaItem, history: [WatchHistoryEntry], preferFurthest: Bool, now: Date = Date()) {
        groups = DetailFormatting.groupedEpisodes(item.videos)
        snapshot = DetailEpisodeSnapshot(item: item, groups: groups, entries: history,
                                         preferFurthest: preferFurthest, now: now)
        for (index, group) in groups.enumerated() {
            groupIndex[group.season] = index
            guard group.season > 0 else { continue }
            seasonCount += 1
            episodeCount += group.episodes.count
            if earliestUnwatchedSeason == nil, snapshot.seasons[group.season]?.isEmpty == false,
               !snapshot.watchedSeasons.contains(group.season) {
                earliestUnwatchedSeason = group.season
            }
        }
    }

    func group(_ season: Int) -> SeasonGroup? {
        guard let index = groupIndex[season] else { return nil }
        return groups[index]
    }
}

struct DetailSourceTarget: Hashable, Sendable {
    let profile: UUID?
    let title: String
    let type: MediaType
    let videoID: String?
    let season: Int?
    let episode: Int?

    init(item: MediaItem, video: Video?, profile: UUID?) {
        self.profile = profile
        title = item.id
        type = item.type
        videoID = video?.id
        season = video?.season
        episode = video?.episode
    }
}

/// A command belongs to one visit, even if the user reopens the same episode
/// before SwiftUI has retired its previous view.
struct DetailSourcePanel: Equatable {
    var video: Video?
    var explicit = false
    var startOver: Bool?
    var followsTitle = false
    var sharesLoader = false
}

enum DetailFocus: Hashable {
    case play, sources, barPlay, barSources, startOver, shuffle, watched, save, more, retry, back
    case episode(String), episodePlay(String), episodeMenu(String), timeline(String)
    case episodeSearch, seasonMenu
}

extension EnvironmentValues {
    @Entry var detailFocus: FocusState<DetailFocus?>.Binding? = nil
    @Entry var detailBar = false
    @Entry var detailRestoring = false
    @Entry var detailSourceMarkOpacity: Double = 1
}

/// Geometry samples update the backing art, never the whole Details tree.
/// Preserve the unrounded destination across temporary changes in document
/// height (a lazy stack can be much shorter during its first layout).
@MainActor @Observable
final class DetailScrollMemory {
    private(set) var offset: CGFloat = 0
    @ObservationIgnored private var held: CGFloat?
    @ObservationIgnored private var pending: CGFloat?
    @ObservationIgnored private var measured: CGFloat?

    func hold() {
        if held == nil { held = pending ?? offset }
    }

    func restore(remounted: Bool = false) -> CGFloat {
        let destination = held ?? pending ?? offset
        held = nil
        pending = (!remounted && measured == destination) || destination == 0 ? nil : destination
        return destination
    }

    func record(_ y: CGFloat, maximum: CGFloat, userInitiated: Bool) -> CGFloat? {
        guard y.isFinite, maximum.isFinite, maximum >= 0 else { return nil }
        if userInitiated && held == nil { pending = nil }
        let value = min(maximum, max(0, y))
        measured = value
        if let target = held ?? pending {
            let destination = min(target, maximum)
            if value != destination { return destination }
            // A temporarily clipped document is not a new reading position.
            if held != nil || value != target { return nil }
            pending = nil
        }
        if offset != value { offset = value }
        return nil
    }
}

struct DetailScrollSample: Equatable {
    let offset: CGFloat
    let maximum: CGFloat

    init?(_ geometry: ScrollGeometry, axis: Axis = .vertical) {
        if axis == .vertical {
            guard geometry.containerSize.height > 0, geometry.contentSize.height > 0 else { return nil }
            offset = geometry.contentOffset.y + geometry.contentInsets.top
            maximum = max(0, geometry.contentSize.height + geometry.contentInsets.top
                          + geometry.contentInsets.bottom - geometry.containerSize.height)
        } else {
            guard geometry.containerSize.width > 0, geometry.contentSize.width > 0 else { return nil }
            offset = geometry.contentOffset.x + geometry.contentInsets.leading
            maximum = max(0, geometry.contentSize.width + geometry.contentInsets.leading
                          + geometry.contentInsets.trailing - geometry.containerSize.width)
        }
    }
}

/// Keep scroll updates inside each list. The source rows can be unmounted
/// altogether between visits, or temporarily hidden by native playback.
struct DetailSourceScroll: ViewModifier {
    let memory: DetailScrollMemory?
    let active: Bool
    var axis: Axis = .vertical
    var sharedPosition: Binding<ScrollPosition>? = nil
    @State private var position = ScrollPosition()
    @State private var userScrolling = false
    @State private var mounted = false
    @State private var activated = false

    private func scroll(to point: CGFloat) {
        let binding = sharedPosition ?? $position
        if axis == .horizontal { binding.wrappedValue.scrollTo(x: point) }
        else { binding.wrappedValue.scrollTo(y: point) }
    }

    func body(content: Content) -> some View {
        if let memory {
            content
                .scrollPosition(sharedPosition ?? $position)
                .onChange(of: active, initial: true) { _, visible in
                    if visible {
                        let point = memory.restore(remounted: !activated)
                        if point > 0 || activated { scroll(to: point) }
                        activated = true
                    } else { memory.hold() }
                    mounted = visible
                }
                .onScrollPhaseChange { _, phase in
                    userScrolling = phase == .interacting || phase == .decelerating
                }
                .onScrollGeometryChange(for: DetailScrollSample?.self) { geometry in
                    DetailScrollSample(geometry, axis: axis)
                } action: { _, sample in
                    guard let sample, mounted, active else { return }
                    if let point = memory.record(sample.offset, maximum: sample.maximum, userInitiated: userScrolling) {
                        scroll(to: point)
                    }
                }
                .onDisappear { mounted = false; activated = false }
        } else if let sharedPosition {
            content.scrollPosition(sharedPosition)
        } else { content }
    }
}

/// A bookmark is scoped to the complete playback target. These controls
/// survive closing the picker, whereas countdowns and play commands do not.
@MainActor @Observable
final class DetailSourceBookmark {
    enum Focus: Hashable {
        case provider(String?), resolution(String?), search, stream(String)
    }

    var provider: String?
    var resolution: String?
    var search = ""
    var showsSearch = false
    var showAll = false
    @ObservationIgnored var focus: Focus?
    let scroll = DetailScrollMemory()

    func applyFilters(to query: DetailSourceQuery) -> DetailSourceQuery {
        var filtered = query
        filtered.provider = provider
        filtered.resolution = resolution
        filtered.search = search
        filtered.showAll = showAll
        return filtered
    }

    func restoredFocus(in rows: DetailSourceProjection, settled: Bool, desktop: Bool) -> Focus? {
        switch focus {
        case .search where showsSearch: return .search
        case .resolution(let value) where !desktop: return .resolution(value)
        case .stream(let id):
            if rows.indices[id] != nil { return .stream(id) }
            if !settled { return nil }
        case .provider(let id) where desktop:
            if id == nil || rows.providers.contains(where: { $0.id == id }) { return .provider(id) }
            if !settled { return nil }
        default: break
        }
        // Never focus Play as the fallback for a disappeared row.
        guard desktop else { return nil }
        return .provider(rows.providers.first(where: { $0.id == provider })?.id)
    }
}

@MainActor @Observable
final class DetailSourceVisit {
    let target: DetailSourceTarget
    let bookmark: DetailSourceBookmark
    private let explicit: Bool
    private(set) var active = true
    private(set) var acceptsPlayback = false

    init(target: DetailSourceTarget, bookmark: DetailSourceBookmark, explicit: Bool) {
        self.target = target
        self.explicit = explicit
        self.bookmark = bookmark
    }

    func enablePlayback() { if active { acceptsPlayback = true } }

    func permitsPlayback(for requested: DetailSourceTarget, automatic: Bool) -> Bool {
        active && acceptsPlayback && requested == target && !(automatic && explicit)
    }

    func cancel() {
        bookmark.scroll.hold()
        active = false
        acceptsPlayback = false
    }
}

/// Keep episode search on the page even when enrichment converts a lone
/// section into a tab group and SwiftUI replaces the section's local state.
struct DetailEpisodeFilter: Equatable {
    var query = ""
    var showsSearch = false
    var showsWatched = false
}

/// Only a change of destination can start a transition. Resolving a missing
/// episode updates the existing visit in place without touching its motion.
@MainActor @Observable
final class DetailSourcePresentation {
    struct Move: Equatable {
        let revision: UInt64
        let opening: Bool
        let animated: Bool
        var destination: CGFloat { opening ? 1 : 0 }
    }

    private(set) var retained: DetailSourcePanel?
    private(set) var visit: DetailSourceVisit?
    private(set) var moving: Move?
    private(set) var selectedSeason = -1
    private(set) var selectedVideo: Video?
    var episodeFilter = DetailEpisodeFilter()
    private(set) var episodeScroll = DetailScrollMemory()
    private(set) var returnFocus: DetailFocus?
    @ObservationIgnored private var revision: UInt64 = 0
    @ObservationIgnored private var resumeRequest: UUID?
    @ObservationIgnored private var bookmarks: [DetailSourceTarget: DetailSourceBookmark] = [:]
    let scroll = DetailScrollMemory()

    var panel: DetailSourcePanel? { visit?.active == true ? retained : nil }
    var isOpen: Bool { panel != nil }

    static func shouldAnimate(reduced: Bool, keyboard: Bool, snapshot: Bool) -> Bool {
        !reduced && !keyboard && !snapshot
    }

    func beginResume() -> UUID {
        let request = UUID()
        resumeRequest = request
        return request
    }

    func cancelResumeFallback() { resumeRequest = nil }

    func consumeResumeFallback(_ request: UUID) -> Bool {
        guard resumeRequest == request else { return false }
        resumeRequest = nil
        return true
    }

    func open(_ next: DetailSourcePanel, target: DetailSourceTarget, focus: DetailFocus?,
              animated: Bool) -> Move? {
        cancelResumeFallback()
        guard panel != next || visit?.target != target else { return nil }
        let opening = !isOpen
        if retained == nil { returnFocus = focus }
        else if let focus, opening || !next.followsTitle { returnFocus = focus }
        visit?.cancel()
        let bookmark = bookmarks[target] ?? DetailSourceBookmark()
        bookmarks[target] = bookmark
        visit = DetailSourceVisit(target: target, bookmark: bookmark, explicit: next.explicit)
        retained = next
        if !next.followsTitle, let video = next.video { selectedVideo = video }
        if !opening {
            if moving == nil { visit?.enablePlayback() }
            return nil
        }
        return begin(opening: true, animated: animated)
    }

    func takeReturnFocus() -> DetailFocus? {
        defer { returnFocus = nil }
        return returnFocus
    }

    func selectSeason(_ season: Int) {
        guard season != selectedSeason else { return }
        selectedSeason = season
        if selectedVideo?.season != season { selectedVideo = nil }
        episodeFilter.query = ""
        episodeFilter.showsWatched = false
        episodeScroll = DetailScrollMemory()
    }

    func close(animated: Bool) -> Move? {
        cancelResumeFallback()
        // Escape also completes an already reversing pointer transition.
        if !animated, moving?.opening == false { return begin(opening: false, animated: false) }
        guard isOpen else { return nil }
        // Invalidate synchronously. A timer may wake before onDisappear, or
        // before SwiftUI has even evaluated the closing panel's body.
        visit?.cancel()
        return begin(opening: false, animated: animated)
    }

    private func begin(opening: Bool, animated: Bool) -> Move {
        revision &+= 1
        let move = Move(revision: revision, opening: opening, animated: animated)
        moving = move
        return move
    }

    @discardableResult
    func finish(_ move: Move) -> Bool {
        guard moving == move else { return false }
        moving = nil
        if move.opening { visit?.enablePlayback() }
        else {
            retained = nil
            visit = nil
        }
        return true
    }
}

/// One scalar drives the moving panel, the shade, and the same picture used
/// by the page. Child views have fixed frames and no insertion transitions.
struct DetailSourcePose: Equatable {
    let progress: CGFloat
    let desktop: Bool
    let docked: Bool

    init(progress: CGFloat, desktop: Bool, docked: Bool) {
        self.progress = min(1, max(0, progress))
        self.desktop = desktop
        self.docked = docked
    }

    var copyOpacity: Double { desktop ? max(0, 1 - 2 * Double(progress)) : 1 }
    var panelOpacity: Double { desktop ? Double(progress) : 1 }
    // Do not superimpose the two title marks even at an interrupted midpoint.
    var markOpacity: Double { max(0, 2 * Double(progress) - 1) }
    var shade: Double { Double(progress) * (desktop ? 0.6 : docked ? 0 : 0.44) }
    func translation(width: CGFloat) -> CGFloat {
        (1 - progress) * (desktop ? min(48, width * 0.08) : width)
    }
}

struct DetailSourceSurface<Art: View, Picker: View>: AnimatableModifier {
    var progress: CGFloat
    let desktop: Bool
    let docked: Bool
    let width: CGFloat
    let mounted: Bool
    @ViewBuilder let artwork: (DetailSourcePose) -> Art
    @ViewBuilder let picker: () -> Picker
    @Environment(\.layoutDirection) private var direction

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let pose = DetailSourcePose(progress: mounted ? progress : 0, desktop: desktop, docked: docked)
        ZStack(alignment: .trailing) {
            artwork(pose)
            content.opacity(pose.copyOpacity)
            LinearGradient(colors: [.black.opacity(desktop ? pose.shade / 3 : pose.shade),
                                    .black.opacity(pose.shade)], startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false).accessibilityHidden(true)
            picker()
                .environment(\.detailSourceMarkOpacity, pose.markOpacity)
                .opacity(pose.panelOpacity)
                .offset(x: (direction == .rightToLeft ? -1 : 1) * pose.translation(width: width))
                .transition(.identity)
        }
    }
}

/// The page owns the request, even when the picker is closed. Keep per-addon
/// progress in this small observer instead of invalidating the whole hero.
@MainActor
final class DetailSources: ObservableObject {
    let loader = StreamsLoader()
}

struct DetailSourceStatus: Equatable {
    let target: DetailSourceTarget
    let playable: Bool
    let checking: Bool
}

extension EnvironmentValues {
    /// A context menu or sheet can own keyboard focus while its title
    /// remains visible. A hidden tab or covered window must still suspend.
    var detailContentVisible: Bool {
        mountsBrowseContent && (artworkIsVisible ?? screenIsActive)
    }
}

struct DetailSourceMonitor: View {
    let item: MediaItem
    let video: Video?
    let target: DetailSourceTarget
    let retry: Int
    @ObservedObject var loader: StreamsLoader
    @State private var handledRetry = 0
    @Environment(\.detailContentVisible) private var active

    private struct Request: Equatable {
        let target: DetailSourceTarget
        let retry: Int
    }
    let onStatus: (DetailSourceStatus) -> Void

    var body: some View {
        let requested = loader.hasRequested(item: item, video: video, settings: .shared)
        let status = DetailSourceStatus(target: target,
                                       playable: requested && loader.hasPlayableSource,
                                       checking: !requested || loader.isLoading || loader.pendingPlugins > 0
                                         || (loader.streams.isEmpty && loader.emptyMessage == nil && loader.errorMessage == nil))
        Color.clear
            .onChange(of: active ? status : nil, initial: true) { _, next in
                if let next { onStatus(next) }
            }
            .task(id: active ? Request(target: target, retry: retry) : nil) {
                guard active, !Task.isCancelled else { return }
                if retry != handledRetry {
                    handledRetry = retry
                    if loader.hasRequested(item: item, video: video, settings: .shared) {
                        await loader.retry(item: item, video: video, settings: .shared)
                        return
                    }
                }
                await loader.load(item: item, video: video, settings: .shared)
            }
    }
}

/// The source action is available even when the series provider has no
/// episode list. Never send a series ID to a movie-style stream request.
struct DetailEpisodePrompt: View {
    let item: MediaItem
    let groups: [SeasonGroup]
    let loading: Bool
    let error: String?
    let retry: () -> Void
    let close: () -> Void
    let choose: (Video) -> Void
    @State private var season = ""
    @State private var episode = ""
    @Environment(\.isEnabled) private var enabled
    @Environment(\.screenIsActive) private var screenIsActive
    @FocusState private var seasonFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Sources").font(.system(size: 20, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Droplet(icon: "xmark", size: 32, accessibilityTitle: "Close source picker", action: close)
            }
            Text(item.name).font(.system(size: 13)).foregroundStyle(DetailPalette.secondary)
            if loading {
                DetailLoadingShape().frame(height: 16)
                DetailLoadingShape().frame(width: 184, height: 16)
                Text("Loading episodes…").font(.system(size: 13))
            } else {
                Text(error ?? "No episode is selected.").foregroundStyle(DetailPalette.secondary)
                if error != nil { Button("Retry metadata", action: retry) }
            }
            LabeledContent("Season") { TextField("0 for specials", text: $season).focused($seasonFocused) }
            LabeledContent("Episode") { TextField("Episode number", text: $episode) }
            let target = EpisodeWatchWindow.manualVideo(seriesID: item.id, groups: groups, season: season, episode: episode)
            Button("Find sources") { if let target { choose(target) } }
                .disabled(target == nil)
            Spacer(minLength: 0)
        }
        .textFieldStyle(.roundedBorder)
        .onChange(of: enabled && screenIsActive, initial: true) { _, active in
            if active && season.isEmpty && episode.isEmpty { seasonFocused = true }
        }
        .padding(22)
        .foregroundStyle(DetailPalette.ink)
        .background(DetailPalette.canvas, in: RoundedRectangle(cornerRadius: 20))
        .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(DetailPalette.line) }
    }
}

extension MetaScreenSettings {
    /// The fresh profile follows the approved reading order. Existing custom
    /// ordering and visibility survive the move from tabs to a continuous page.
    func detailFlow(series: Bool) -> [MetaSectionKey] {
        let defaults = MetaSectionKey.allCases.filter { !$0.isPinned }
        let order = sections.map(\.key).filter { !$0.isPinned }
        let preferred: [MetaSectionKey] = [.episodes, .cast, .details, .production, .trailers,
                                           .collection, .moreLikeThis, .comments]
        var result = [MetaSectionKey]()
        for key in order == defaults ? preferred : order {
            guard isEnabled(key), series || key != .episodes else { continue }
            let destination: MetaSectionKey = key == .production ? .details : key
            if !result.contains(destination) { result.append(destination) }
        }
        return result
    }
}

extension DetailSplitSource {
    /// A recommended row is not a selected file. Only a confirmed selection
    /// supplies marks, including the meaningful case of an unmarked file.
    static func resolve(target: DetailSourceTarget, status: DetailSourceStatus?,
                        selectedMarks: [DetailFormatMark]?, lookupPending: Bool,
                        hasTarget: Bool, metadataReady: Bool, discoveryEnabled: Bool) -> Self {
        let current = status?.target == target ? status : nil
        return Self(hasPlayableSource: hasTarget && (selectedMarks != nil || current?.playable == true),
                    isChecking: hasTarget ? (current?.checking ?? discoveryEnabled) || lookupPending : !metadataReady,
                    marks: hasTarget ? selectedMarks ?? [] : [])
    }
}
