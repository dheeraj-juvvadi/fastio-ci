import FastioRecsBridge
import Foundation
import SwiftUI
import Combine
import OSLog

// MARK: - Catalog fetch seam
//
// Cinemeta rejects a `limit` extra (HTTP 504), so the hero must ask for the
// catalog exactly as the shelf does and trim locally. The protocol lets a test
// hand the loader a client that fails on any `limit`.

protocol HomeCatalogClient: Sendable {
    func catalog(type: String, id: String, skip: Int?, limit: Int?) async throws -> CatalogResponse
}

extension AddonClient: HomeCatalogClient {}

enum HomeHeroLog {
    private static let logger = Logger(subsystem: "fastio", category: "home.hero")

    /// The error kind only; AddonError descriptions carry URLs we must not log.
    static func errorKind(_ error: Error) -> String {
        guard let error = error as? AddonError else { return "other" }
        switch error {
        case .offline: return "offline"
        case .http(let status, _): return "http(\(status))"
        case .invalidURL: return "invalidURL"
        case .decoding: return "decoding"
        case .transport: return "transport"
        }
    }

    static func catalogFailed(type: String, id: String, error: Error) {
        logger.error("hero catalog \(type, privacy: .public)/\(id, privacy: .public) failed: \(errorKind(error), privacy: .public)")
    }
}
// MARK: - Hero layout
//
// 1:1 port of `homeHeroLayout` (HomeHeroSection.kt) — the breakpoint table
// that drives hero height, content width and fade bands. Desktop widths
// (>=1200) clamp the hero to 440pt with a 0.56 content column.

struct HomeHeroLayout {
    let isTablet: Bool
    let heroHeight: CGFloat
    let contentMaxWidth: CGFloat
    let contentWidthFraction: CGFloat
    let contentHorizontalPadding: CGFloat
    let contentVerticalPadding: CGFloat
    let bottomFadeHeight: CGFloat
    let logoWidthFraction: CGFloat
}

func homeHeroLayout(width: CGFloat) -> HomeHeroLayout {
    if width >= 1024 {
        return HomeHeroLayout(
            isTablet: true,
            heroHeight: 640,
            contentMaxWidth: 470,
            contentWidthFraction: 1,
            contentHorizontalPadding: 48,
            contentVerticalPadding: 0,
            bottomFadeHeight: 243,
            logoWidthFraction: 0.85
        )
    } else if width >= 840 {
        return HomeHeroLayout(
            isTablet: true,
            heroHeight: min(max(width * 0.46, 340), 420),
            contentMaxWidth: 560,
            contentWidthFraction: 0.62,
            contentHorizontalPadding: 40,
            contentVerticalPadding: 20,
            bottomFadeHeight: 180,
            logoWidthFraction: 0.56
        )
    } else if width >= 600 {
        return HomeHeroLayout(
            isTablet: true,
            heroHeight: min(max(width * 0.58, 320), 380),
            contentMaxWidth: 520,
            contentWidthFraction: 0.72,
            contentHorizontalPadding: 32,
            contentVerticalPadding: 18,
            bottomFadeHeight: 170,
            logoWidthFraction: 0.54
        )
    }
    return HomeHeroLayout(
        isTablet: false,
        heroHeight: min(max(width * 1.16, 360), 760),
        contentMaxWidth: 480,
        contentWidthFraction: 1.0,
        contentHorizontalPadding: 24,
        contentVerticalPadding: 16,
        bottomFadeHeight: 220,
        logoWidthFraction: 0.62
    )
}

// MARK: - Hero loader
//
// Pulls a handful of marquee titles from the best catalog the installed
// addons offer: Cinemeta first, then featured/trending-style catalogs.

enum HomeHeroSourcePlan {
    static let fallbackLimit = 3

    /// Enabled catalogs not already used as hero sources, in saved shelf order.
    static func fallbackIDs(after primary: [String], from all: [String]) -> [String] {
        var used = Set(primary)
        return all.filter { used.insert($0).inserted }
    }
}

/// A hero item together with where it came from. The kicker needs the source
/// catalog's name and the item's real position in that catalog; the pager
/// index is meaningless once several sources are interleaved.
struct HomeHeroEntry: Identifiable, Equatable, Sendable {
    let id: String
    let item: MediaItem
    let catalogName: String
    let rank: Int?

    init(item: MediaItem, catalogName: String, rank: Int?) {
        id = Self.id(for: item)
        self.item = item
        self.catalogName = catalogName
        self.rank = rank
    }

    static func id(for item: MediaItem) -> String { "\(item.type.rawValue)/\(item.id)" }

    var artworkURL: URL? { Self.artworkURL(for: item) }

    static func artworkURL(for item: MediaItem) -> URL? {
        for value in [item.background, item.poster] {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty,
                  let url = URL(string: value) else { continue }
            let scheme = url.scheme?.lowercased()
            if url.isFileURL || ((scheme == "http" || scheme == "https") && url.host?.isEmpty == false) { return url }
        }
        return nil
    }

    /// Round-robin the sources so one large catalog cannot hide another, and
    /// keep each item's own catalog rank (never its position in the merger).
    static func interleave(
        _ sources: [(name: String, items: [MediaItem])],
        limit: Int = 6,
        include: (MediaItem) -> Bool = { _ in true }
    ) -> [HomeHeroEntry] {
        guard limit > 0 else { return [] }
        var seen = Set<String>()
        var result: [HomeHeroEntry] = []
        let depth = sources.map(\.items.count).max() ?? 0
        outer: for index in 0..<depth {
            for source in sources where index < source.items.count {
                let item = source.items[index]
                guard include(item) else { continue }
                let entry = HomeHeroEntry(item: item, catalogName: source.name, rank: index + 1)
                guard seen.insert(entry.id).inserted else { continue }
                result.append(entry)
                if result.count == limit { break outer }
            }
        }
        return result
    }
}

@MainActor
final class HomeHeroLoader: ObservableObject {
    /// Canonical source order, independent of the order the providers finish.
    @Published private(set) var entries: [HomeHeroEntry]?
    private(set) var activeKey: String?
    private(set) var finishedKey: String?
    private var generation: UInt64 = 0
    let selection = HomeHeroSelection()
    private var presentation: [HomeHeroEntry]?
    private typealias Source = (name: String, items: [MediaItem])
    private static let limit = 8

    /// Both presentations use the same result. Keep the current title even
    /// when switching from an eight-title desktop to a six-title carousel.
    func visibleEntries(desktop: Bool) -> [HomeHeroEntry]? {
        guard !desktop, let presentation, presentation.count > 6 else { return presentation }
        var visible = Array(presentation.prefix(6))
        if let id = selection.id, let selected = presentation.dropFirst(6).first(where: { $0.id == id }) {
            visible[5] = selected
        }
        return visible
    }

    typealias ClientFactory = @Sendable (InstalledAddon) -> (any HomeCatalogClient)?
    private let clientFactory: ClientFactory

    init(clientFactory: @escaping ClientFactory = { $0.makeClient() }) {
        self.clientFactory = clientFactory
    }

    func load(sections: [HomeCatalogSection], fallback: [HomeCatalogSection] = [],
              key: String, pages: HomeCatalogPages? = nil, preferences: HomePreferences? = nil) async {
        // A cancelled load can leave a perfectly good first frame. Keep that
        // frame on reappearance, but only a completed merge can skip the work.
        guard !Task.isCancelled, finishedKey != key else { return }
        generation &+= 1
        let token = generation
        if activeKey != key {
            activeKey = key
            finishedKey = nil
            selection.id = nil
            presentation = nil
            if entries != nil { entries = nil }
        }
        let preferences = preferences ?? Settings.shared.home
        let now = Date()
        let eligible: @Sendable (MediaItem) -> Bool = { item in
            preferences.permits(item, now: now) && HomeHeroEntry.artworkURL(for: item) != nil
        }
        var sources = await batches(from: sections, pages: pages, token: token, eligible: eligible)
        var result = HomeHeroEntry.interleave(sources, limit: Self.limit, include: eligible)
        if result.isEmpty, token == generation, !Task.isCancelled {
            // No speculative fan-out across an entire library. Try only a
            // few distinct, enabled alternatives and stop at the first hit.
            let ids = HomeHeroSourcePlan.fallbackIDs(after: sections.map(\.id), from: fallback.map(\.id))
            for id in ids.prefix(HomeHeroSourcePlan.fallbackLimit) {
                guard token == generation, !Task.isCancelled else { return }
                guard let section = fallback.first(where: { $0.id == id }) else { continue }
                sources = await batches(from: [section], pages: pages, token: token, eligible: eligible)
                result = HomeHeroEntry.interleave(sources, limit: Self.limit, include: eligible)
                if !result.isEmpty { break }
            }
        }
        guard token == generation, !Task.isCancelled else { return }
        finishedKey = key
        publish(result) { id in
            // Only a deeply paged selection needs this check. A same-key
            // retry may legitimately have removed or filtered the old title.
            result.count == Self.limit && sources.contains { source in
                source.items.contains { HomeHeroEntry.id(for: $0) == id && eligible($0) }
            }
        }
    }

    private func publish(_ result: [HomeHeroEntry], eligibleBeyondLimit: (String) -> Bool = { _ in false }) {
        guard entries != result else { return }
        var visible = result
        // Read selection at publication, after any manual or automatic turns.
        // Leave the selected tile in its painted slot, including its original
        // artwork if a higher-ranked duplicate came from a different provider.
        if let id = selection.id, let previous = presentation,
           let slot = previous.firstIndex(where: { $0.id == id }),
           visible.contains(where: { $0.id == id }) || eligibleBeyondLimit(id) {
            visible.removeAll { $0.id == id }
            visible.insert(previous[slot], at: min(slot, visible.count))
            if visible.count > Self.limit { visible.removeLast() }
        } else {
            selection.id = visible.first?.id
        }
        presentation = visible
        entries = result
    }

    private func batches(from candidates: [HomeCatalogSection], pages: HomeCatalogPages?,
                         token: UInt64, eligible: @Sendable (MediaItem) -> Bool) async -> [Source] {
        let factory = clientFactory
        return await withTaskGroup(of: (Int, [MediaItem]).self) { group in
            for (position, section) in candidates.enumerated() {
                group.addTask {
                    guard !Task.isCancelled, section.catalog.canDiscover,
                          let client = factory(section.addon) else { return (position, []) }
                    do {
                        let page = try await client.homePageOne(section, sharing: pages)
                        return (position, Array(page.prefix(12)))
                    } catch {
                        if !Task.isCancelled {
                            HomeHeroLog.catalogFailed(type: section.catalog.type, id: section.catalog.id, error: error)
                        }
                        return (position, [])
                    }
                }
            }
            var sources = candidates.map { (name: $0.title, items: [MediaItem]()) }
            for await (position, items) in group {
                guard token == generation, !Task.isCancelled else {
                    group.cancelAll()
                    return []
                }
                sources[position].items = items
                if entries == nil, !items.isEmpty {
                    let first = HomeHeroEntry.interleave([sources[position]], limit: Self.limit, include: eligible)
                    if !first.isEmpty { publish(first) }
                }
            }
            guard token == generation, !Task.isCancelled else { return [] }
            return sources
        }
    }

    nonisolated static func rank(_ section: HomeCatalogSection) -> (Int, Int, Int) {
        let haystack = "\(section.addon.name) \(section.addon.manifest?.id ?? "")".lowercased()
        let cinemeta = haystack.contains("cinemeta") ? 0 : 1
        let catalogRank: Int
        switch section.catalog.id.lowercased() {
        case "featured", "imdbrating": catalogRank = 0
        case "top": catalogRank = 1
        case "trending": catalogRank = 2
        case "popular": catalogRank = 3
        case "year": catalogRank = 4
        default: catalogRank = 5
        }
        let typeRank = section.catalog.type == "movie" ? 0 : 1
        return (cinemeta, catalogRank, typeRank)
    }
}

// MARK: - Width measurement

private struct HeroWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

// MARK: - Hero skeleton
//
// Spec §8: while the catalog requests are in flight, the hero shows the art
// placeholder at its final size with a 1.2 s opacity pulse — not a flat block.

struct HomeHeroSkeletonView: View {
    var height: CGFloat = 495
    @State private var width: CGFloat = 0

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Theme.raised
                .frame(width: width > 0 ? width * 0.82 : nil, alignment: .trailing)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)

            VStack(alignment: .leading, spacing: 14) {
                HomeShimmer(corner: 6).frame(width: 340, height: 90)
                HomeShimmer(corner: 6).frame(width: 260, height: 13)
                HomeShimmer(corner: 24).frame(width: 180, height: 48)
            }
            .padding(.leading, 24)
            .padding(.bottom, 80)
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .clipped()
        .background(
            GeometryReader { geo in
                Color.clear.preference(key: HeroWidthKey.self, value: geo.size.width)
            }
        )
        .onPreferenceChange(HeroWidthKey.self) { if width != $0 { width = $0 } }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private extension HeroMetrics {
    static func columnWidth(in width: CGFloat) -> CGFloat {
        guard width > 0 else { return 0 }
        return min(max(width - 96, 0), copyWidth)
    }
}

/// Selection changes synchronously. Only the pager and the decoded image
/// animate, so the button targets and title never wait for the carousel.
enum HomeHeroTransition: Equatable, Sendable {
    case immediate, manual, automatic

    init(automatic: Bool, reduceMotion: Bool) {
        self = reduceMotion ? .immediate : (automatic ? .automatic : .manual)
    }

    func duration(desktop: Bool) -> TimeInterval {
        switch self {
        case .immediate: 0
        case .manual: 0.18
        case .automatic: desktop ? 0.4 : 0.5
        }
    }

    func animation(desktop: Bool) -> Animation? {
        switch self {
        case .immediate: nil
        case .manual: .easeOut(duration: duration(desktop: desktop))
        case .automatic: desktop ? NuvioDesktop.standard(400) : .easeInOut(duration: duration(desktop: false))
        }
    }
}

struct HomeHeroSection: View {
    let entries: [HomeHeroEntry]
    var height: CGFloat = 495
    var onOpenDetails: ((MediaItem) -> Void)? = nil
    var onPlay: ((MediaItem) -> Void)? = nil
    var onAddToLibrary: ((MediaItem) -> Void)? = nil

    var trailerAutoplay = false
    var trailerRouteActive = true
    var recommendation = false
    /// Shared with the Gallery style so switching keeps the selected title.
    var selection: HomeHeroSelection? = nil
    var desktopLayout: NuvioHeroLayout? = nil
    var desktopBackground: MetaBackgroundMode = .normal
    @State private var onscreen = false
    @State private var movieActive = false
    @State private var explicitTrailer: String?
    @State private var finishedTrailer: String?
    @State private var unavailableTrailer: String?
    @State private var resolvedTrailer: (owner: String, key: String)?
    @State private var selectedID: String?
    @State private var nextAutomaticID: String?
    @State private var automaticChange = false
    @State private var hovering = false
    @State private var width: CGFloat = 0
    @State private var visible = true
    /// Item whose Play tap already opened Details, so a second click cannot
    /// push a duplicate screen while navigation is in flight.
    @State private var playPendingItemID: String?

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.screenIsActive) private var screenIsActive
    @Environment(\.mountsBrowseContent) private var mounted
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.railWidth) private var railWidth
    @ObservedObject private var history = WatchHistory.shared
    @ObservedObject private var library = LibraryStore.shared

    @ObservedObject private var posterPreview = PosterHoverSession.shared
    @Environment(\.homeScrollActivity) private var homeScroll

    private let autoAdvance: TimeInterval = 8
    private var transition: HomeHeroTransition {
        HomeHeroTransition(automatic: automaticChange, reduceMotion: reduceMotion)
    }

    private var currentIndex: Int {
        guard let id = selectedID ?? selection?.id else { return 0 }
        return entries.firstIndex(where: { $0.id == id }) ?? 0
    }
    private var currentEntry: HomeHeroEntry? { entries.isEmpty ? nil : entries[currentIndex] }
    private var nextEntry: HomeHeroEntry? {
        entries.count > 1 ? entries[(currentIndex + 1) % entries.count] : nil
    }

    /// The carousel moves on its own only when nobody is using it.
    private var autoplaying: Bool {
        mounted && onscreen && !reduceMotion && scenePhase == .active && screenIsActive && visible
            && trailerRouteActive && !movieActive && homeScroll?.moving != true && (desktopLayout != nil || !hovering)
            && playPendingItemID == nil && trailerRequest == nil && entries.count > 1
    }

    private var trailerRequest: String? {
        guard mounted, !recommendation, !posterPreview.reservesTrailer, let id = currentEntry?.id, id != finishedTrailer, playPendingItemID == nil else { return nil }
        return HomeBannerTrailer.shouldRequest(active: visible && trailerRouteActive && screenIsActive && scenePhase == .active,
            visible: onscreen, movieActive: movieActive, explicit: explicitTrailer == id,
            automatic: trailerAutoplay, reduceMotion: reduceMotion, scrolling: homeScroll?.moving == true) ? id : nil
    }

    private func recordPreview() {
        guard let item = currentEntry?.item, let media = RecsMedia(item: item) else { return }
        ForYouHost.shared.record(.preview, media: media)
    }

    private func endTrailer(_ owner: String, unavailable: Bool = false) {
        guard owner == currentEntry?.id else { return }
        finishedTrailer = owner
        unavailableTrailer = unavailable ? owner : nil
        explicitTrailer = nil
        resolvedTrailer = nil
    }

    private struct Tick: Equatable { let id: String?; let running: Bool }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            if recommendation, selection == nil, entries.count == 1, let item = entries.first?.item {
                RecommendationHero(item: item, height: height, open: onOpenDetails)
            } else {
                // Keep the carousel's generic tree out of the single-card
                // layout. Its state and selection still belong to this view.
                AnyView(carousel)
            }
        }
    }

    private var carousel: some View {
        ZStack(alignment: .bottomLeading) {
            if entries.isEmpty {
                Theme.raised
            } else if let desktopLayout, let currentEntry {
                if mounted || voiceOver {
                    NuvioDesktopHero(
                        entry: currentEntry, entries: entries, index: currentIndex,
                        layout: desktopLayout, mode: desktopBackground,
                        trailerID: resolvedTrailer?.owner == trailerRequest ? resolvedTrailer?.key : nil,
                        completed: recordPreview, finish: { endTrailer(currentEntry.id) },
                        open: { onOpenDetails?(currentEntry.item) }, advance: { advance(to: $0) },
                        transition: transition
                    )
                }
            } else {
                // A trailer covers the same mounted artwork. Closing it or
                // paging during playback must not start another cold decode.
                if mounted || voiceOver { backdrop }
                classicForeground
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .artContext(!entries.isEmpty)
        .background(
            GeometryReader { geo in
                Color.clear.preference(key: HeroWidthKey.self, value: geo.size.width)
            }
        )
        .onPreferenceChange(HeroWidthKey.self) { if width != $0 { width = $0 } }
        .background(HomeShelfMarker(id: "home-hero", threshold: 0.65) {
            if !recommendation, onscreen != $0 { onscreen = $0 }
        })
        .onReceive(PlayerBridge.shared.$state.map(\.isActive).removeDuplicates()) {
            if !recommendation, movieActive != $0 { movieActive = $0 }
        }
        .task(id: trailerRequest) {
            resolvedTrailer = nil
            guard let owner = trailerRequest, let item = currentEntry?.item else { return }
            if explicitTrailer != owner { try? await Task.sleep(for: .milliseconds(800)) }
            guard !Task.isCancelled, owner == trailerRequest else { return }
            let key = await HomeBannerTrailer.resolve(item)
            guard !Task.isCancelled, owner == trailerRequest else { return }
            if let key { resolvedTrailer = (owner, key) }
            else { endTrailer(owner, unavailable: true) }
        }
        .onChange(of: currentEntry?.id) { _, id in
            if selectedID != id { selectedID = id }
            if let selection, let id, selection.id != id { selection.id = id }
            explicitTrailer = nil
            finishedTrailer = nil
            unavailableTrailer = nil
            resolvedTrailer = nil
        }
        .onChange(of: mounted && onscreen && trailerRouteActive && screenIsActive && scenePhase == .active && !movieActive) { _, active in
            if !active { explicitTrailer = nil; resolvedTrailer = nil }
        }
        .onHover { if desktopLayout == nil && hovering != $0 { hovering = $0 } }
        .onAppear {
            if !visible { visible = true }
            let id = currentEntry?.id
            if selectedID != id { selectedID = id }
            if selection?.id != id { selection?.id = id }
        }
        .onDisappear {
            guard !recommendation else { return }
            if visible { visible = false }
            if playPendingItemID != nil { playPendingItemID = nil }
        }
        // A late catalog can change the next slide without changing this
        // one. Keep the eight-second clock in sync with the painted pager.
        .onChange(of: nextEntry?.id, initial: true) { _, next in nextAutomaticID = next }
        .task(id: Tick(id: currentEntry?.id, running: autoplaying)) {
            guard autoplaying, let origin = currentEntry?.id else { return }
            try? await Task.sleep(for: .seconds(autoAdvance))
            guard !Task.isCancelled, autoplaying, currentEntry?.id == origin, let nextAutomaticID else { return }
            select(nextAutomaticID, automatic: true)
        }
        .task(id: upcomingArt, priority: .utility) {
            guard let plan = upcomingArt else { return }
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            guard !Task.isCancelled, homeScroll?.moving != true else { return }
            await ImagePipeline.shared.prefetch(urls: [plan.url], targetSize: plan.size, scale: plan.scale)
        }
    }

    @ViewBuilder private var classicForeground: some View {
        if let trailer = resolvedTrailer, trailer.owner == trailerRequest {
            VStack(spacing: 0) {
                HomeTrailerPlayer(videoID: trailer.key, onCompleted: recordPreview, onFinish: { endTrailer(trailer.owner) })
                    .id(trailer.owner)
                    .accessibilityLabel("Trailer for " + (currentEntry?.item.name ?? "selected title"))
                HStack {
                    Text(currentEntry?.item.name ?? "").font(FFont.body.weight(.semibold)).lineLimit(1)
                    Spacer()
                    if entries.count > 1 {
                        Droplet(icon: "chevron.left", size: 32, accessibilityTitle: "Previous featured title") {
                            advance(to: (currentIndex + entries.count - 1) % entries.count)
                        }
                        Droplet(icon: "chevron.right", size: 32, accessibilityTitle: "Next featured title") {
                            advance(to: (currentIndex + 1) % entries.count)
                        }
                    }
                    PillButton(title: "Close preview", icon: "xmark", height: 32) { endTrailer(trailer.owner) }
                }
                .padding(.horizontal, 32).padding(.vertical, 8)
                .background(Theme.canvas)
            }
        } else {
            if !recommendation, let entry = currentEntry {
                HomeHeroBadges(item: entry.item).id(entry.id)
            }
            if mounted || voiceOver {
                heroContent
                if !recommendation { tray }
            }
        }
    }

    private func advance(to next: Int) {
        guard entries.indices.contains(next), next != currentIndex else { return }
        select(entries[next].id, automatic: false)
    }

    private func select(_ id: String, automatic: Bool) {
        automaticChange = automatic
        selectedID = id
        selection?.id = id
    }

    private struct ArtworkPlan: Equatable {
        let url: URL
        let size: CGSize
        let scale: CGFloat
    }

    private var upcomingArt: ArtworkPlan? {
        guard !recommendation, autoplaying, width > 0,
              let url = nextEntry?.artworkURL,
              url != currentEntry?.artworkURL else { return nil }
        let size = desktopLayout?.imageSize(rail: railWidth) ??
            HomeClassicBackdrop.imageSize(width: width + railWidth, height: height)
        return ArtworkPlan(url: url, size: size, scale: displayScale)
    }

    // MARK: Layers

    private var backdrop: some View {
        HomeClassicBackdrop(url: currentEntry?.artworkURL, height: height, diskOnly: recommendation,
                            transition: transition)
        .contentShape(Rectangle())
        .onTapGesture { if let item = currentEntry?.item { onOpenDetails?(item) } }
        .mask(alignment: .bottomTrailing) {
            // Home only: pinned to the hero frame so the drifting picture is
            // always gone where the frame ends (no edge while scrolling). It
            // reaches past the rail and above the window so nothing else clips.
            if recommendation {
                Rectangle().padding(.leading, -(railWidth + 64)).padding(.top, -CGFloat(HomeHeroFade.overscan))
            } else {
                LinearGradient(stops: HomeHeroFade.stops(height: Double(height)).map {
                    Gradient.Stop(color: .black.opacity($0.opacity), location: CGFloat($0.location))
                }, startPoint: .top, endPoint: .bottom)
                .frame(width: max(width, 1) + railWidth + 64, height: height + CGFloat(HomeHeroFade.overscan))
            }
        }
    }

    @ViewBuilder
    private var heroContent: some View {
        if let entry = currentEntry {
            let item = entry.item
            VStack(alignment: .leading, spacing: 0) {
                TitleLogo(title: item.name, logo: item.logo, box: HeroMetrics.logo(width: width, height: height),
                          diskOnly: recommendation)
                if !recommendation {
                    HeroFacts(item: item)
                        .padding(.top, 18)
                    if let overview = item.description, !overview.isEmpty {
                        HeroOverview(text: overview, lines: height < 520 ? 2 : 3)
                            .padding(.top, 12)
                    }
                    actionRow(for: item)
                        .padding(.top, 22)
                }
            }
            .frame(width: HeroMetrics.columnWidth(in: width), alignment: .leading)
            .padding(.leading, HeroMetrics.leading)
            .padding(.bottom, HeroMetrics.bottom)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        }
    }

    private func actionRow(for item: MediaItem) -> some View {
        let label = playLabel(for: item, progress: heroProgress(for: item))
        return actionButtons(for: item, label: label)
    }

    private func actionButtons(for item: MediaItem, label: PlayLabelValue) -> some View {
        FGlassGroup(spacing: 10) {
            HStack(spacing: 10) {
                PlayCapsule(
                    title: label.title,
                    sub: label.subtitle,
                    progress: label.fraction,
                    isLoading: playPendingItemID == item.id,
                    accessibilityTitle: "\(label.title) \(item.name)",
                    action: {
                        guard playPendingItemID == nil else { return }
                        playPendingItemID = item.id
                        onPlay?(item)
                    }
                )
                .preheatTarget(playPreheat(for: item))
                PillButton(title: "Details", icon: "info.circle", height: 48) {
                    onOpenDetails?(item)
                }
                if let owner = currentEntry?.id {
                    let loading = trailerRequest == owner && resolvedTrailer == nil
                    Droplet(icon: unavailableTrailer == owner ? "film.slash" : (loading ? "xmark" : "film"), size: 48,
                            accessibilityTitle: loading ? "Cancel trailer preview" : "Preview trailer for \(item.name)") {
                        if loading { endTrailer(owner) }
                        else { finishedTrailer = nil; explicitTrailer = owner }
                    }
                    .disabled(unavailableTrailer == owner)
                    .help(unavailableTrailer == owner ? "No trailer available" : (loading ? "Cancel preview" : "Preview trailer"))
                }
                let saved = library.isSaved(id: item.id, type: item.type.rawValue)
                Droplet(icon: saved ? "bookmark.fill" : "bookmark", size: 48,
                        accessibilityTitle: saved ? "Remove \(item.name) from library" : "Add \(item.name) to library") {
                    _ = library.toggle(item)
                }
                .burst(when: saved)
            }
        }
    }

    private func heroProgress(for item: MediaItem) -> PlayProgress? {
        HomeHeroProgress.progress(for: item, entries: history.entries)
    }

    private func playPreheat(for item: MediaItem) -> ControlPreheat? {
        guard playPendingItemID == nil else { return nil }
        let shelf = Settings.shared.home.showContinueWatching ? history.continueWatching : []
        return ControlPreheat.home(item, history: history.entries, shelf: shelf,
                                   on: "home-hero/" + HomeHeroEntry.id(for: item), scope: .current)
    }

    /// Slim pager instead of a thumbnail strip: the art is already on screen,
    /// so six more copies of it only added weight. The current mark fills while
    /// the title is on, so the change never comes as a surprise.
    private var tray: some View {
        HStack(spacing: 0) {
            ForEach(0..<min(entries.count, 8), id: \.self) { slot in
                let active = slot == currentIndex
                Button { advance(to: slot) } label: {
                    Capsule()
                        .fill(Theme.ink.opacity(active ? 0.34 : 0.26))
                        .overlay(alignment: .leading) {
                            if active {
                                PagerFill(running: autoplaying, seconds: autoAdvance)
                                    .id("\(slot)/\(autoplaying)")
                            }
                        }
                        .clipShape(Capsule())
                        .frame(width: active ? 40 : 8, height: 4)
                        .padding(.horizontal, 5)
                        .frame(minHeight: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(entries[slot].item.name)
                .accessibilityLabel(entries[slot].item.name)
                .accessibilityValue("\(slot + 1) of \(entries.count)")
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .animation(transition.animation(desktop: false), value: currentIndex)
        .padding(.trailing, width < 1200 ? 27 : 43)
        .padding(.bottom, HeroMetrics.bottom + 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
    }
}

/// The parent ForYouFeature owns visibility, focus and selection. A single
/// recommendation needs no timer, player subscription or width feedback.
private struct RecommendationHero: View {
    let item: MediaItem
    let height: CGFloat
    let open: ((MediaItem) -> Void)?
    @Environment(\.railWidth) private var railWidth

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            ArtBackdrop(url: (item.background ?? item.poster).flatMap(URL.init(string:)),
                        height: height, diskOnly: true)
                .contentShape(Rectangle())
                .onTapGesture { open?(item) }
                .mask(alignment: .bottomTrailing) {
                    Rectangle().padding(.leading, -(railWidth + 64)).padding(.top, -CGFloat(HomeHeroFade.overscan))
                }
            GeometryReader { geometry in
                let width = geometry.size.width
                TitleLogo(title: item.name, logo: item.logo, box: HeroMetrics.logo(width: width, height: height),
                          diskOnly: true)
                    .riseOnAppear(0)
                    .frame(width: HeroMetrics.columnWidth(in: width), alignment: .leading)
                    .padding(.leading, HeroMetrics.leading)
                    .padding(.bottom, HeroMetrics.bottom)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .id(item.id)
                    .transition(.asymmetric(insertion: .identity,
                                            removal: .opacity.animation(.easeOut(duration: 0.18))))
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .artContext()
    }
}

private struct PagerFill: View {
    let running: Bool
    let seconds: TimeInterval
    @State private var full = false

    var body: some View {
        Capsule().fill(Theme.ink)
            .frame(width: full || !running ? 40 : 4)
            .onAppear {
                guard running else { return }
                withAnimation(.linear(duration: seconds)) { full = true }
            }
    }
}

// MARK: - Hero copy shared by Home and a title's page

struct HeroFacts: View {
    let item: MediaItem
    var certification: String? = nil
    var showRating = true

    private var values: [String] {
        [DetailFormatting.releaseLine(item),
         item.genres.flatMap { $0.isEmpty ? nil : $0.prefix(2).joined(separator: ", ") },
         DetailFormatting.runtimeLabel(item.runtime)]
            .compactMap { $0 }.filter { !$0.isEmpty }
    }
    private var rating: String? {
        showRating ? item.rating.flatMap { $0 > 0 ? String(format: "%.1f", $0) : nil } : nil
    }

    var body: some View {
        HStack(spacing: 14) {
            if let rating {
                HStack(spacing: 5) {
                    Image(systemName: "star.fill").font(.system(size: 11)).foregroundStyle(Theme.warn)
                    Text(rating).jbs(14, .semibold).foregroundStyle(Theme.ink)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Rated \(rating) out of 10")
            }
            ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                Text(value).jbs(14).foregroundStyle(Theme.ink.opacity(0.86))
            }
            if let certification, !certification.isEmpty {
                Text(certification).jbs(12, .semibold).foregroundStyle(Theme.ink.opacity(0.86))
                    .padding(.horizontal, 6).frame(height: 20)
                    .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.ink.opacity(0.36), lineWidth: 1) }
                    .accessibilityLabel("Rated \(certification)")
            }
        }
        .lineLimit(1)
        .monospacedDigit()
        .accessibilityElement(children: .combine)
    }
}

struct HeroOverview: View {
    let text: String
    var lines = 3

    var body: some View {
        Text(text)
            .jbs(15)
            .lineSpacing(5)
            .foregroundStyle(Theme.ink.opacity(0.86))
            .lineLimit(lines)
            .truncationMode(.tail)
            .frame(maxWidth: 520, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .help(text)
    }
}

// MARK: - Preheat shared by Play and Resume controls

/// The work one control may start while the pointer closes in on it. The verb
/// leads the identifier, so a title's Play, Resume and Details controls never
/// share an active warm.
struct ControlPreheat {
    let id: String
    let destination: PreheatDestination
    /// How far into the history a view may look while it updates.
    static let recentRows = 200

    private init(_ verb: String, _ control: String, _ destination: PreheatDestination) {
        id = "\(verb)/\(control)"
        self.destination = destination
    }

    static func play(_ item: MediaItem, on control: String, scope: PlaybackSourceAttempt.Scope) -> Self {
        Self("play", control, .playback(.init(item: item, action: .play, scope: scope)))
    }

    static func resume(_ item: MediaItem, on control: String, scope: PlaybackSourceAttempt.Scope) -> Self {
        Self("resume", control, .playback(.init(item: item, action: .resume, scope: scope)))
    }

    /// Read-only, for a click that opens the title's page.
    static func details(_ item: MediaItem, on control: String) -> Self {
        Self("details", control, .poster(item, diskOnly: false))
    }

    /// A title's own Play button. A warm is given a title, not an episode, so
    /// a show qualifies only when Play resumes the episode it last had open.
    static func title(_ item: MediaItem, resumes: Bool, on control: String,
                      scope: PlaybackSourceAttempt.Scope) -> Self? {
        if resumes { return .resume(item, on: control, scope: scope) }
        guard item.type != .series, item.type != .tv else { return nil }
        return .play(item, on: control, scope: scope)
    }

    /// Play on Home opens the title's page and starts from there. A show
    /// moving on to another episode has no source to warm yet, and a row Home
    /// prefetches is warm already, so for those only the page is read.
    static func home(_ item: MediaItem, history: [WatchHistoryEntry], shelf: [WatchHistoryEntry],
                     on control: String, scope: PlaybackSourceAttempt.Scope) -> Self {
        let show = item.type == .series || item.type == .tv
        let saved = resumable(in: history).first { $0.itemID == item.id && $0.isEpisode == show }
        guard !prefetched(shelf).contains(saved?.id ?? item.id) else { return details(item, on: control) }
        return title(item, resumes: saved != nil, on: control, scope: scope) ?? details(item, on: control)
    }

    /// The rows of `shelf` that `ContinueWatchingPrefetcher` warms by itself.
    /// A second warm would take over their bytes, then drop them once the
    /// pointer moved to another title.
    static func prefetched(_ shelf: [WatchHistoryEntry]) -> Set<String> {
        Set(ContinueWatchingPrefetcher.Target.leading(shelf).map(\.key))
    }

    /// Each title's newest row, if it can be resumed. This is the row that
    /// `ResumePlaybackCoordinator.cachedSource` opens, so Resume on an older
    /// episode of the same show would warm the wrong one.
    static func resumable(in history: [WatchHistoryEntry]) -> [WatchHistoryEntry] {
        var films = Set<String>(), shows = Set<String>()
        return history.prefix(recentRows).filter { row in
            let show = row.mediaType == "series" || row.mediaType == "tv"
            // A watched mark on a whole show is not one of its episodes.
            guard row.isEpisode == show else { return false }
            let newest = show ? shows.insert(row.itemID).inserted : films.insert(row.itemID).inserted
            return newest && !row.isEffectivelyCompleted && row.positionSeconds > 0
        }
    }
}

extension View {
    /// Fills the control's frame from behind. The control keeps its identity,
    /// and so its focus and animation, while its target comes and goes. Apply
    /// it inside `disabled`, which is what withdraws the target.
    func preheatTarget(_ control: ControlPreheat?) -> some View {
        background {
            if let control {
                Color.clear
                    .preheatTarget(id: control.id, destination: control.destination)
                    .allowsHitTesting(false)
            }
        }
    }
}
