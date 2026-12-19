import FastioRecsBridge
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
    /// Enabled catalogs not already used as hero sources, in saved shelf order.
    static func fallbackIDs(after primary: [String], from all: [String]) -> [String] {
        let used = Set(primary)
        return all.filter { !used.contains($0) }
    }
}

/// A hero item together with where it came from. The kicker needs the source
/// catalog's name and the item's real position in that catalog; the pager
/// index is meaningless once several sources are interleaved.
struct HomeHeroEntry: Identifiable, Equatable {
    let item: MediaItem
    let catalogName: String
    let rank: Int?

    var id: String { "\(item.type.rawValue)/\(item.id)" }

    /// Round-robin the sources so one large catalog cannot hide another, and
    /// keep each item's own catalog rank (never its position in the merger).
    static func interleave(
        _ sources: [(name: String, items: [MediaItem])],
        limit: Int = 6,
        include: (MediaItem) -> Bool = { _ in true }
    ) -> [HomeHeroEntry] {
        var seen = Set<String>()
        var result: [HomeHeroEntry] = []
        let depth = sources.map(\.items.count).max() ?? 0
        outer: for index in 0..<depth {
            for source in sources where index < source.items.count {
                let item = source.items[index]
                guard include(item),
                      seen.insert("\(item.type.rawValue)/\(item.id)").inserted else { continue }
                result.append(HomeHeroEntry(item: item, catalogName: source.name, rank: index + 1))
                if result.count == limit { break outer }
            }
        }
        return result
    }
}

@MainActor
final class HomeHeroLoader: ObservableObject {
    @Published private(set) var entries: [HomeHeroEntry]?
    private var loadedKey: String?
    private var generation = 0

    typealias ClientFactory = @Sendable (InstalledAddon) -> HomeCatalogClient?
    private let clientFactory: ClientFactory

    init(clientFactory: @escaping ClientFactory = { $0.makeClient() as HomeCatalogClient? }) {
        self.clientFactory = clientFactory
    }

    func load(sections: [HomeCatalogSection], fallback: [HomeCatalogSection] = [],
              key: String) async {
        // Only a completed load for this key short-circuits. An in-flight load
        // left `entries` nil, so a replacement task must start its own fetch.
        guard loadedKey == key, entries != nil else {
            await startLoad(sections: sections, fallback: fallback, key: key)
            return
        }
    }

    private func startLoad(sections: [HomeCatalogSection], fallback: [HomeCatalogSection],
                           key: String) async {
        generation += 1
        let token = generation
        loadedKey = key
        entries = nil
        let preferences = Settings.shared.home

        // Every selected hero source is raced; the six-item cap is applied to
        // the merged, interleaved result below.
        var result = await mergedEntries(from: sections, preferences: preferences)

        // If every chosen hero source failed (or returned nothing playable),
        // walk the remaining enabled catalogs until one produces a hero.
        if result.isEmpty {
            let allowed = Set(HomeHeroSourcePlan.fallbackIDs(after: sections.map(\.id),
                                                             from: fallback.map(\.id)))
            let candidates = fallback.filter { allowed.contains($0.id) }
            for section in candidates {
                if Task.isCancelled || token != generation { break }
                result = await mergedEntries(from: [section], preferences: preferences)
                if !result.isEmpty { break }
            }
        }

        // A stale task never writes state. The current task clears the key on
        // cancellation so the next `.task` runs a fresh load.
        guard token == generation else { return }
        guard !Task.isCancelled else {
            loadedKey = nil
            return
        }
        entries = result
    }

    /// Race the candidate catalogs instead of fetching them serially (A4) and
    /// interleave their results so one large catalog cannot hide another.
    private func mergedEntries(from candidates: [HomeCatalogSection],
                               preferences: HomePreferences) async -> [HomeHeroEntry] {
        let factory = clientFactory
        let batches = await withTaskGroup(of: (Int, [MediaItem]).self) { group in
            for (position, section) in candidates.enumerated() {
                group.addTask {
                    guard section.catalog.canDiscover, let client = factory(section.addon) else { return (position, []) }
                    // No `limit` extra: Cinemeta (and shelves generally) treat an
                    // unrecognised extra as an error. Trim to 12 after the fact.
                    do {
                        let response = try await client.catalog(
                            type: section.catalog.type,
                            id: section.requestCatalogID,
                            skip: nil,
                            limit: nil
                        )
                        return (position, Array(response.metas.prefix(12)))
                    } catch {
                        HomeHeroLog.catalogFailed(type: section.catalog.type,
                                                  id: section.catalog.id,
                                                  error: error)
                        return (position, [])
                    }
                }
            }
            var collected: [(Int, [MediaItem])] = []
            for await batch in group { collected.append(batch) }
            return collected.sorted { $0.0 < $1.0 }
        }

        let sources = batches.map { (name: candidates[$0.0].title, items: $0.1) }
        return HomeHeroEntry.interleave(sources) { item in
            preferences.permits(item) && (item.background != nil || item.poster != nil)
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
        .onPreferenceChange(HeroWidthKey.self) { width = $0 }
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
    @State private var onscreen = false
    @State private var movieActive = false
    @State private var explicitTrailer: String?
    @State private var finishedTrailer: String?
    @State private var unavailableTrailer: String?
    @State private var resolvedTrailer: (owner: String, key: String)?
    @State private var index = 0
    /// False until `index` has taken the shared selection, so the first frame
    /// already shows the remembered title instead of flashing the first one.
    @State private var adoptedSelection = false
    @State private var hovering = false
    @State private var width: CGFloat = 0
    @State private var visible = true
    /// Item whose Play tap already opened Details, so a second click cannot
    /// push a duplicate screen while navigation is in flight.
    @State private var playPendingItemID: String?

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.screenIsActive) private var screenIsActive
    @Environment(\.mountsBrowseContent) private var mounted
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.railWidth) private var railWidth
    @ObservedObject private var history = WatchHistory.shared
    @ObservedObject private var library = LibraryStore.shared

    @ObservedObject private var posterPreview = PosterHoverSession.shared

    private let autoAdvance: TimeInterval = 8

    private var currentIndex: Int {
        guard !entries.isEmpty else { return 0 }
        if !adoptedSelection, let remembered = selection?.index(in: entries.map(\.id)) { return remembered }
        return index % entries.count
    }
    private var currentEntry: HomeHeroEntry? { entries.isEmpty ? nil : entries[currentIndex] }

    /// The carousel moves on its own only when nobody is using it.
    private var autoplaying: Bool {
        mounted && !reduceMotion && scenePhase == .active && screenIsActive && visible && !hovering
            && playPendingItemID == nil && trailerRequest == nil && entries.count > 1
    }

    private var trailerRequest: String? {
        guard mounted, !recommendation, !posterPreview.reservesTrailer, let id = currentEntry?.id, id != finishedTrailer, playPendingItemID == nil else { return nil }
        return HomeBannerTrailer.shouldRequest(active: visible && trailerRouteActive && screenIsActive && scenePhase == .active,
            visible: onscreen, movieActive: movieActive, explicit: explicitTrailer == id,
            automatic: trailerAutoplay, reduceMotion: reduceMotion) ? id : nil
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

    private struct Tick: Hashable { let index: Int; let running: Bool; let count: Int }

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
            } else if let trailer = resolvedTrailer, trailer.owner == trailerRequest {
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
                backdrop
                if !recommendation, let item = currentEntry?.item {
                    HomeHeroBadges(item: item)
                        .id(item.id)
                        .transition(.opacity)
                }
                heroContent
                    .id(currentEntry?.item.id)
                    .transition(.asymmetric(insertion: .identity,
                                            removal: .opacity.animation(.easeOut(duration: 0.18))))
                if !recommendation { tray }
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
        .onPreferenceChange(HeroWidthKey.self) { width = $0 }
        .onScrollVisibilityChange(threshold: 0.65) {
            if !recommendation, onscreen != $0 { onscreen = $0 }
        }
        .onReceive(PlayerBridge.shared.$state.map(\.isActive).removeDuplicates()) {
            if !recommendation, movieActive != $0 { movieActive = $0 }
        }
        .task(id: trailerRequest) {
            resolvedTrailer = nil
            guard let owner = trailerRequest, let item = currentEntry?.item else { return }
            if explicitTrailer != owner { try? await Task.sleep(for: .milliseconds(800)) }
            guard !Task.isCancelled else { return }
            let key = await HomeBannerTrailer.resolve(item)
            guard !Task.isCancelled, owner == trailerRequest else { return }
            if let key { resolvedTrailer = (owner, key) }
            else { endTrailer(owner, unavailable: true) }
        }
        .onChange(of: currentEntry?.id) { _, id in
            if let selection, let id { selection.id = id }
            explicitTrailer = nil
            finishedTrailer = nil
            unavailableTrailer = nil
            resolvedTrailer = nil
        }
        .onChange(of: mounted && onscreen && trailerRouteActive && screenIsActive && scenePhase == .active && !movieActive) { _, active in
            if !active { explicitTrailer = nil; resolvedTrailer = nil }
        }
        .onHover { hovering = $0 }
        .onAppear {
            visible = true
            if let selection, let remembered = selection.index(in: entries.map(\.id)) {
                if remembered != index { index = remembered }
            } else if let selection, selection.id == nil {
                selection.id = currentEntry?.id
            }
            if !adoptedSelection { adoptedSelection = true }
        }
        .onDisappear {
            guard !recommendation else { return }
            if visible { visible = false }
            if playPendingItemID != nil { playPendingItemID = nil }
        }
        .task(id: Tick(index: index, running: autoplaying, count: entries.count)) {
            guard autoplaying else { return }
            try? await Task.sleep(for: .seconds(autoAdvance))
            guard !Task.isCancelled else { return }
            advance(to: (index + 1) % entries.count)
        }
        .task(id: upcomingArt, priority: .utility) {
            guard let plan = upcomingArt else { return }
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            await ImagePipeline.shared.prefetch(urls: plan.urls, targetSize: plan.size, scale: plan.scale)
        }
        .onChange(of: entries.count) { _, count in
            if index >= count { index = 0 }
        }
    }

    private func advance(to next: Int) {
        withAnimation(.easeInOut(duration: reduceMotion ? 0.15 : 0.5)) {
            index = next
        }
    }

    private struct ArtworkPlan: Equatable {
        let urls: [URL]
        let size: CGSize
        let scale: CGFloat
    }

    private var upcomingArt: ArtworkPlan? {
        guard mounted, entries.count > 2, visible, onscreen, width > 0, screenIsActive, scenePhase == .active,
              trailerRouteActive, !movieActive else { return nil }
        let urls = (1...min(3, entries.count - 1)).compactMap { step -> URL? in
            let item = entries[(currentIndex + step) % entries.count].item
            return (item.background ?? item.poster).flatMap { URL(string: $0) }
        }
        return ArtworkPlan(urls: urls, size: CGSize(width: width, height: height), scale: displayScale)
    }

    // MARK: Layers

    private var backdrop: some View {
        ArtBackdrop(url: (currentEntry?.item.background ?? currentEntry?.item.poster).flatMap(URL.init(string:)),
                    height: height, diskOnly: recommendation)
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
                    .riseOnAppear(0)
                if !recommendation {
                    HeroFacts(item: item)
                        .padding(.top, 18)
                        .riseOnAppear(1)
                    if let overview = item.description, !overview.isEmpty {
                        HeroOverview(text: overview, lines: height < 520 ? 2 : 3)
                            .padding(.top, 12)
                            .riseOnAppear(2)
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
        .animation(reduceMotion ? nil : Motion.sheet, value: currentIndex)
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
