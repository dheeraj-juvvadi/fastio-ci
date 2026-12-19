import FastioRecs
import FastioRecsBridge
import SwiftUI

extension RecsPage.Card {
    var mediaItem: MediaItem {
        MediaItem(id: "tmdb:\(id.tmdb)", type: id.kind == .movie ? .movie : .series,
                  name: name, poster: poster, background: backdrop)
    }
}

/// Observe the page only while this slot is mounted on the visible Home route.
struct HomeForYouSlot<Fallback: View>: View {
    let snapshotPage: RecsPage?
    let padding: CGFloat
    let heroHeight: CGFloat
    let focus: FocusState<String?>.Binding
    let open: (MediaItem) -> Void
    let play: (MediaItem) -> Void
    @ViewBuilder let fallback: () -> Fallback

    var body: some View {
        if let page = snapshotPage ?? ForYouHost.shared.page {
            HomeForYou(page: page, padding: padding, heroHeight: heroHeight, focus: focus, open: open, play: play)
        } else {
            fallback()
        }
    }
}

struct HomeForYou: View {
    let page: RecsPage
    let padding: CGFloat
    let heroHeight: CGFloat
    let focus: FocusState<String?>.Binding
    let open: (MediaItem) -> Void
    let play: (MediaItem) -> Void

    var body: some View {
        // Home A, one grid: the header, the lead feature, every row and the
        // Spotlight card all start at the shelf padding. The lead feature is
        // an inset card, never a second full-bleed hero mid-page.
        LazyVStack(alignment: .leading, spacing: 36) {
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
            ForEach(page.rows, id: \.id) { row in
                HomeCatalogRowSection(title: row.label, items: row.cards.map(\.mediaItem),
                                      sectionPadding: padding, onOpenDetails: open, onPlay: play,
                                      rowFocus: focus, rowID: "for-you/" + row.id, recommendations: row.cards)
                    .id("for-you/" + row.id)
            }
            if let spotlight = page.spotlight {
                // Read once per render from local stores (not observed):
                // only approved treatments with real data are drawn.
                let facts = HomeSpotlightFacts.from(card: spotlight,
                                                    known: Array(Settings.shared.home.seriesMetadata.values),
                                                    history: WatchHistory.shared.entries)
                if let treatment = facts.treatment {
                    HomeSpotlightCard(card: spotlight, facts: facts, treatment: treatment, open: open, play: play)
                        .padding(.horizontal, padding)
                        .padding(.top, treatment == .animeBreakout ? 44 : 0)
                        .id("spotlight/" + spotlight.mediaItem.id)
                }
            }
        }
    }

    private func feature(_ card: RecsPage.Card, row: String, height: CGFloat) -> some View {
        ForYouFeature(card: card, row: row, height: height, open: open, play: play)
            .id(card.id)
    }
}

private struct ForYouFeature: View {
    let card: RecsPage.Card
    let row: String
    let height: CGFloat
    let open: (MediaItem) -> Void
    let play: (MediaItem) -> Void
    @State private var interaction = ForYouCardInteraction()

    var body: some View {
        let item = card.mediaItem
        HomeHeroSection(entries: [HomeHeroEntry(item: item, catalogName: "", rank: nil)],
                        height: height, onOpenDetails: { select($0, action: open) },
                        onPlay: { select($0, action: play) }, recommendation: true)
            .onScrollVisibilityChange(threshold: 0.5) { visible in
                interaction.visibility(visible, item: item, card: card, row: row, slot: 0)
            }
            .onHover { interaction.hover($0, item: item) }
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

    var body: some View {
        Button("More like this") { feedback(.moreLikeThis) }
        Button("Not now") { feedback(.notNow) }
        Button("Not for me") { feedback(.notForMe) }
        Button("Already seen") { feedback(.alreadySeen) }
    }
}

/// SwiftUI retains the object for each mounted card. Its counters are deliberately
/// outside Observation so a pointer move or visibility transition cannot redraw Home.
@MainActor
final class ForYouCardInteraction {
    private var visibleSince: ContinuousClock.Instant?
    private var startedAt: Date?
    private var context: ForYouHost.Context?
    private var exposure: ForYouExposure?
    private var hoverSince: ContinuousClock.Instant?

    func visibility(_ visible: Bool, item: MediaItem, card: RecsPage.Card, row: String, slot: Int) {
        guard let media = RecsMedia(item: item) else { return }
        if visible {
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
