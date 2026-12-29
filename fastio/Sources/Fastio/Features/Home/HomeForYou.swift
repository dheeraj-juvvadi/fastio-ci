import FastioRecs
import FastioRecsBridge
import SwiftUI

extension RecsPage.Card {
    var mediaItem: MediaItem {
        MediaItem(id: "tmdb:\(id.tmdb)", type: id.kind == .movie ? .movie : .series,
                  name: name, poster: poster, background: backdrop, logo: logo)
    }

    func premiumEligible(at now: Date, history: [WatchHistoryEntry],
                         identities: ForYouSpotlightIdentity = .init()) -> Bool {
        guard template == "premium-home", id.kind == .movie, let premiumUntil, premiumUntil > now,
              poster?.isEmpty == false else { return false }
        return !history.contains { $0.mediaType == "movie" && identities.title($0.itemID, type: .movie) == id }
    }

    /// Use an actual provider video ID if known. A numeric episode metadata
    /// identifier alone is not a valid playback ID.
    func sourceVideo(for target: HomeSpotlightFacts.Episode, in item: MediaItem,
                     identities: ForYouSpotlightIdentity = .init()) -> Video {
        let suffix = ":\(target.season):\(target.episode)"
        let playable = episodeID.flatMap { candidate -> String? in
            guard candidate.utf8.count <= 160, candidate.hasSuffix(suffix),
                  identities.title(String(candidate.dropLast(suffix.count)), type: .series) == id else { return nil }
            return candidate
        }
        let matches = (item.type == .tv || item.type == .series) && identities.title(item.id, type: .series) == id
        if matches, let videos = item.videos {
            var local: Video?
            for video in videos where video.season == target.season && video.episode == target.episode &&
                !video.id.isEmpty {
                if video.id == playable { return video }
                // Preserve opaque provider IDs, but reject a known conflict
                // even if the separate season and episode fields look right.
                let parts = Video.parseID(video.id)
                if let s = parts.season, let e = parts.episode {
                    guard s == target.season, e == target.episode else { continue }
                    let base = video.id.split(separator: ":", omittingEmptySubsequences: false)
                        .dropLast(2).joined(separator: ":")
                    if let other = identities.title(base, type: .series), other != id { continue }
                }
                if local == nil { local = video }
            }
            if playable == nil, let local { return local }
        }
        return Video(id: playable ?? ((matches ? item.id : mediaItem.id) + suffix),
                     season: target.season, episode: target.episode)
    }
}

/// For You already leaves the view hierarchy when its route is inactive.
/// Keep only the measured height and the positions of matching rails, never
/// the page, artwork, interactions or a SwiftUI scroll proxy.
@MainActor
final class HomeForYouMemory {
    static func showsContent(mounted: Bool, tabVisible: Bool?, active: Bool, focused: Bool) -> Bool {
        // A visible window can lose key status without being covered.
        (tabVisible ?? active) && (mounted || (active && focused))
    }

    private struct Rail {
        let titles: [TitleID]
        let position: BrowseHorizontalScrollMemory
    }
    private var rails: [String: Rail] = [:]
    private(set) var height: CGFloat?

    func record(height: CGFloat) {
        if height.isFinite && height > 0 { self.height = height }
    }

    func positions(for page: RecsPage?, visibleSpotlights: [TitleID]? = nil) -> [String: BrowseHorizontalScrollMemory] {
        guard let page else {
            rails.removeAll()
            height = nil
            return [:]
        }
        var current: [String: Rail] = [:]
        func remember(_ id: String, _ titles: [TitleID]) {
            if let existing = rails[id], existing.titles == titles {
                current[id] = existing
            } else {
                current[id] = Rail(titles: titles, position: BrowseHorizontalScrollMemory())
            }
        }
        for row in page.rows { remember(row.id, row.cards.map(\.id)) }
        let spotlights = visibleSpotlights ?? page.spotlights.map(\.id)
        if !spotlights.isEmpty { remember(HomeSpotlightLayout.rowID, spotlights) }
        rails = current
        return current.mapValues(\.position)
    }
}

/// Observe the page only while this slot is mounted on the visible Home route.
struct HomeForYouSlot<Fallback: View>: View {
    let snapshotPage: RecsPage?
    let memory: HomeForYouMemory
    let padding: CGFloat
    let width: CGFloat
    let heroHeight: CGFloat
    let focus: FocusState<String?>.Binding
    let open: (MediaItem) -> Void
    let play: (MediaItem) -> Void
    let playEpisode: (MediaItem, Video) -> Void
    @ViewBuilder let fallback: () -> Fallback
    @Environment(\.mountsBrowseContent) private var mounted
    @Environment(\.screenIsActive) private var screenActive
    @Environment(\.artworkIsVisible) private var tabVisible

    var body: some View {
        if HomeForYouMemory.showsContent(mounted: mounted, tabVisible: tabVisible, active: screenActive,
                                         focused: focus.wrappedValue?.hasPrefix("for-you/") == true) {
            let page = snapshotPage ?? ForYouHost.shared.page
            let picks = HomeSpotlightPick.visible(page?.spotlights ?? [])
            let positions = memory.positions(for: page, visibleSpotlights: picks.map(\.card.id))
            if let page, page.hero != nil || !picks.isEmpty || !page.rows.isEmpty || page.premium != nil {
                HomeForYou(page: page, picks: picks, positions: positions,
                           padding: padding, width: width, heroHeight: heroHeight,
                           focus: focus, open: open, play: play, playEpisode: playEpisode)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { memory.record(height: $0) }
            } else {
                fallback()
            }
        } else if !mounted || tabVisible == false, let height = memory.height {
            Color.clear.frame(height: height).allowsHitTesting(false).accessibilityHidden(true)
        } else {
            fallback()
        }
    }
}

struct HomeForYou: View {
    let page: RecsPage
    let picks: [HomeSpotlightPick]
    let positions: [String: BrowseHorizontalScrollMemory]
    let padding: CGFloat
    let width: CGFloat
    let heroHeight: CGFloat
    let focus: FocusState<String?>.Binding
    let open: (MediaItem) -> Void
    let play: (MediaItem) -> Void
    let playEpisode: (MediaItem, Video) -> Void

    var body: some View {
        // The lead often sits just below the first viewport. Prepare it
        // alongside Keep watching instead of mounting its artwork in the
        // first few pixels of a wheel gesture. Long lists stay lazy.
        VStack(alignment: .leading, spacing: 26) {
            VStack(alignment: .leading, spacing: 12) {
                RowHeader(title: "For You", action: nil) { EmptyView() }
                    .padding(.horizontal, padding)
                if let hero = page.hero {
                    feature(hero, row: "hero", height: min(420, (heroHeight * 0.7).rounded()))
                        .clipShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                                .strokeBorder(Theme.ink.opacity(0.08), lineWidth: 1)
                        }
                        .padding(.horizontal, padding)
                }
                if !picks.isEmpty {
                    spotlightRow
                        .environment(\.horizontalBrowseMemory, positions[HomeSpotlightLayout.rowID])
                        .id(HomeSpotlightLayout.rowID)
                        .background(HomeShelfMarker(id: HomeSpotlightLayout.rowID))
                }
            }
            if !page.rows.isEmpty || page.premium != nil {
                VStack(alignment: .leading, spacing: 26) {
                    ForEach(page.rows, id: \.id) { row in
                        HomeCatalogRowSection(title: row.label, items: row.cards.map(\.mediaItem),
                                              sectionPadding: padding, onOpenDetails: open, onPlay: play,
                                              rowFocus: focus, rowID: "for-you/" + row.id, recommendations: row.cards)
                            .environment(\.horizontalBrowseMemory, positions[row.id])
                            .id("for-you/" + row.id)
                            .background(HomeShelfMarker(id: "for-you/" + row.id))
                    }
                    if let premium = page.premium {
                        PremiumHomePick(card: premium, open: open, play: play)
                            .padding(.horizontal, padding)
                            .id(premium.id)
                    }
                }
            }
        }
    }

    private var spotlightRow: some View {
        let layout = HomeSpotlightLayout(width: width, padding: padding, count: picks.count)
        return HomeHorizontalRow(id: HomeSpotlightLayout.rowID, itemIDs: picks.map(\.focusID),
                                 sectionPadding: padding, spacing: HomeSpotlightLayout.gap,
                                 rowFocus: focus, trailingPadding: padding) { binding in
            ForEach(picks.enumerated(), id: \.element.card.id) { index, pick in
                HomeSpotlightCard(pick: pick, layout: layout, slot: index, rowFocus: binding,
                                  open: open) { item in playSpotlight(pick, item: item) }
                    .id(pick.focusID)
            }
        }
    }

    private func playSpotlight(_ pick: HomeSpotlightPick, item: MediaItem) {
        guard let target = pick.facts.newEpisode else { play(item); return }
        guard HomeSpotlightPick.visible([pick.card]).first?.facts.newEpisode == target else { open(item); return }
        let ids = ForYouHost.shared.identities
        let series = ids.series(for: pick.card, in: Settings.shared.home.seriesMetadata) ?? item
        playEpisode(series, pick.card.sourceVideo(for: target, in: series, identities: ids))
    }

    private func feature(_ card: RecsPage.Card, row: String, height: CGFloat) -> some View {
        ForYouFeature(card: card, row: row, height: height, open: open, play: play)
            .id(card.id)
    }
}

/// Time-bounded proof belongs to a single feature, never to a full shelf.
private struct PremiumHomePick: View {
    let card: RecsPage.Card
    let open: (MediaItem) -> Void
    let play: (MediaItem) -> Void
    @ObservedObject private var history = WatchHistory.shared
    @Environment(\.screenIsActive) private var active
    @State private var expired = false

    var body: some View {
        if !expired, card.premiumEligible(at: Date(), history: history.entries, identities: ForYouHost.shared.identities) {
            VStack(alignment: .leading, spacing: 12) {
                RowHeader(title: "Now available at home", action: nil) { EmptyView() }
                ForYouFeature(card: card, row: "premium", height: 284, open: open) { item in
                    if card.premiumEligible(at: Date(), history: history.entries, identities: ForYouHost.shared.identities) { play(item) }
                    else { open(item) }
                }
                .clipShape(.rect(cornerRadius: Radius.card))
            }
            .task(id: active) {
                guard active, let until = card.premiumUntil else { return }
                do { try await Task.sleep(for: .seconds(max(0, until.timeIntervalSinceNow))) }
                catch { return }
                expired = true
            }
        }
    }
}

private struct ForYouFeature: View {
    let card: RecsPage.Card
    let row: String
    let height: CGFloat
    let open: (MediaItem) -> Void
    let play: (MediaItem) -> Void
    @State private var interaction = ForYouCardInteraction()
    @Environment(\.screenIsActive) private var active

    var body: some View {
        let item = card.mediaItem
        HomeHeroSection(entries: [HomeHeroEntry(item: item, catalogName: "", rank: nil)],
                        height: height, onOpenDetails: { select($0, action: open) },
                        onPlay: { select($0, action: play) }, recommendation: true)
            .onScrollVisibilityChange(threshold: 0.5) { visible in
                interaction.visibility(visible, active: active, item: item, card: card, row: row, slot: 0)
            }
            .onChange(of: active) { _, active in
                interaction.activity(active, item: item, card: card, row: row, slot: 0)
            }
            .onHomeHover { if active { interaction.hover($0, item: item) } }
            .focusable()
            .onKeyPress(.return) { select(item, action: open); return .handled }
            .onKeyPress(.space) { select(item, action: play); return .handled }
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { select(item, action: open) }
            .onDisappear { interaction.close(item) }
            .contextMenu { ForYouFeedbackMenu { interaction.feedback($0, item: item) } }
    }

    private func select(_ item: MediaItem, action: (MediaItem) -> Void) {
        interaction.selected(item)
        action(item)
    }
}

struct ForYouFeedbackMenu: View {
    let feedback: (Feedback) -> Void
    static let options: [(String, Feedback)] = [
        ("More like this", .moreLikeThis), ("Not now", .notNow),
        ("Not for me", .notForMe), ("Already seen", .alreadySeen)
    ]

    var body: some View {
        ForEach(Self.options, id: \.1) { label, value in Button(label) { feedback(value) } }
    }
}

/// SwiftUI retains the object for each mounted card. Its counters are deliberately
/// outside Observation so a pointer move or visibility transition cannot redraw Home.
@MainActor
final class ForYouCardInteraction {
    private var inViewport = false
    private var visibleSince: ContinuousClock.Instant?
    private var startedAt: Date?
    private var context: ForYouHost.Context?
    private var exposure: ForYouExposure?
    private var hoverSince: ContinuousClock.Instant?

    func visibility(_ visible: Bool, active: Bool = true, item: MediaItem, card: RecsPage.Card, row: String, slot: Int) {
        inViewport = visible
        activity(active, item: item, card: card, row: row, slot: slot)
    }

    func activity(_ active: Bool, item: MediaItem, card: RecsPage.Card, row: String, slot: Int) {
        if !active { hover(false, item: item) }
        guard let media = RecsMedia(item: item) else { return }
        if active && inViewport {
            guard visibleSince == nil, let context = ForYouHost.shared.context(for: media) else { return }
            self.context = context
            visibleSince = .now
            startedAt = .now
            exposure = ForYouExposure(row: row, slot: slot, card: card)
        } else {
            endImpression(media)
        }
    }

    func hover(_ inside: Bool, item: MediaItem) {
        if inside {
            if hoverSince == nil { hoverSince = .now }
        } else if let start = hoverSince {
            hoverSince = nil
            let elapsed = start.duration(to: .now).recsSeconds
            guard elapsed >= 1.5, let media = RecsMedia(item: item) else { return }
            ForYouHost.shared.record(.hover, media: media, value: elapsed, context: context, exposure: exposure)
        }
    }

    func close(_ item: MediaItem) {
        inViewport = false
        hover(false, item: item)
        if let media = RecsMedia(item: item) { endImpression(media) }
    }

    func selected(_ item: MediaItem) {
        guard let media = RecsMedia(item: item), let exposure else { return }
        ForYouHost.shared.select(media, exposure: exposure)
    }

    func feedback(_ action: Feedback, item: MediaItem) {
        guard let media = RecsMedia(item: item) else { return }
        ForYouHost.shared.record(.intent, media: media, context: context, exposure: exposure, feedback: action)
    }

    private func endImpression(_ media: RecsMedia) {
        guard let since = visibleSince, let startedAt, let context, let exposure else { return }
        visibleSince = nil
        let seconds = since.duration(to: .now).recsSeconds
        guard seconds >= 1 else { return }
        ForYouHost.shared.record(.impression, media: media, value: seconds, at: startedAt,
                                 context: context, exposure: exposure, seconds: seconds)
    }
}

extension Duration {
    var recsSeconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

struct ForYouDetailsDwell: ViewModifier {
    let item: MediaItem
    @Environment(\.screenIsActive) private var screenIsActive
    @State private var context: ForYouHost.Context?
    @State private var since: ContinuousClock.Instant?

    func body(content: Content) -> some View {
        content.onChange(of: screenIsActive, initial: true) { _, active in
            if active { begin() } else { end() }
        }
        .onAppear { if screenIsActive { begin() } }
        .onDisappear { end() }
    }

    private func begin() {
        guard since == nil, let media = RecsMedia(item: item),
              let context = ForYouHost.shared.context(for: media) else { return }
        self.context = context
        since = .now
    }

    private func end() {
        guard let since, let context, let media = RecsMedia(item: item) else { return }
        self.since = nil
        self.context = nil
        ForYouHost.shared.record(.details, media: media, value: since.duration(to: .now).recsSeconds, context: context)
    }
}
