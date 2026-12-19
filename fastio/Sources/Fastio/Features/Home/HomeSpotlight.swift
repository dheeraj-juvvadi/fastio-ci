import FastioRecsBridge
import SwiftUI

// MARK: - Spotlight lead treatments
//
// Only the four approved Spotlight treatments (mockups/spotlight, #044) may
// render, and only when the data each one needs is really there:
//   A  anime breakout   – anime, with a cut-out subject over its own backdrop
//   B  anime type title – anime, art shifted left, the name set in type
//   C  film still + title art – the title's own logo over its backdrop
//   D  new episode      – a released episode the profile has not reached yet
// The typographic person card and the plain backdrop fallback were not kept,
// so when nothing qualifies the lead card is not shown at all.

enum HomeSpotlightTreatment: String, Equatable, CaseIterable, Sendable {
    case animeBreakout = "A"
    case animeTypeTitle = "B"
    case filmTitleArt = "C"
    case newEpisode = "D"
}

struct HomeSpotlightFacts: Equatable, Sendable {
    struct Episode: Equatable, Sendable {
        let season: Int
        let episode: Int
    }

    var backdrop: URL?
    var logo: URL?
    var cutout: URL?
    var isAnime = false
    var newEpisode: Episode?

    var treatment: HomeSpotlightTreatment? {
        guard backdrop != nil else { return nil }
        if newEpisode != nil { return .newEpisode }
        if isAnime { return cutout != nil ? .animeBreakout : .animeTypeTitle }
        if logo != nil { return .filmTitleArt }
        return nil
    }

    /// Facts from data already on this Mac: the card itself plus the series
    /// metadata Home keeps for Continue watching and this profile's history.
    /// No network request is made for a Spotlight card.
    static func from(card: RecsPage.Card, known: [MediaItem], history: [WatchHistoryEntry],
                     now: Date = Date(), identities: ForYouSpotlightIdentity = .init()) -> HomeSpotlightFacts {
        let match = known.first { item in
            guard identities.title(item.id, type: item.type) == card.id else { return false }
            return card.id.kind == .movie ? item.type == .movie : item.type == .series || item.type == .tv
        }
        var facts = HomeSpotlightFacts(backdrop: (card.backdrop ?? match?.background).flatMap(URL.init(string:)))
        if card.template != nil {
            switch card.spotlightStyle {
            case .animeBreakout, .animeTypeTitle:
                facts.isAnime = true
                facts.cutout = card.cutout.flatMap(URL.init(string:))
                facts.logo = card.logo.flatMap(URL.init(string:))
            case .filmTitleArt:
                facts.logo = card.logo.flatMap(URL.init(string:))
            case .newEpisode:
                guard let season = card.season, let episode = card.episode,
                      let date = card.episodeRelease, date <= now, now.timeIntervalSince(date) <= 14 * 86_400,
                      !history.contains(where: { entry in
                          guard entry.mediaType == "series" || entry.mediaType == "tv",
                                identities.title(entry.itemID, type: .series) == card.id,
                                let s = entry.season, let e = entry.episode else { return false }
                          return (s, e) >= (season, episode)
                      }) else { return facts }
                facts.newEpisode = Episode(season: season, episode: episode)
                facts.logo = card.logo.flatMap(URL.init(string:))
            case nil:
                break
            }
            return facts
        }
        guard let match else { return facts }
        facts.logo = match.logo.flatMap(URL.init(string:))
        facts.isAnime = (match.genres ?? []).contains { $0.caseInsensitiveCompare("Anime") == .orderedSame }
        facts.newEpisode = newEpisode(for: match, history: history, now: now, identities: identities)
        return facts
    }

    /// The first episode after the furthest one watched, if it was released
    /// within the last fortnight.
    static func newEpisode(for item: MediaItem, history: [WatchHistoryEntry], now: Date,
                           identities: ForYouSpotlightIdentity = .init()) -> Episode? {
        guard item.type == .series || item.type == .tv else { return nil }
        let resolved = identities.title(item.id, type: .series)
        let watched = history.lazy.filter { row in
            guard row.mediaType == "series" || row.mediaType == "tv",
                  row.season != nil, row.episode != nil else { return false }
            return row.itemID == item.id || (resolved != nil && identities.title(row.itemID, type: .series) == resolved)
        }
        guard let furthest = watched.max(by: { ($0.season ?? 0, $0.episode ?? 0) < ($1.season ?? 0, $1.episode ?? 0) }),
              let next = HomeHeroProgress.nextEpisode(after: furthest, in: item),
              let season = next.season, let episode = next.episode,
              let released = homeReleaseDate(next.released),
              released <= now, now.timeIntervalSince(released) <= 14 * 86_400 else { return nil }
        return Episode(season: season, episode: episode)
    }
}

/// The lead card itself, 640 × 252 on the For You grid (the approved size).
struct HomeSpotlightCard: View {
    let card: RecsPage.Card
    let facts: HomeSpotlightFacts
    let treatment: HomeSpotlightTreatment
    let open: (MediaItem) -> Void
    let play: (MediaItem) -> Void

    static let size = CGSize(width: 640, height: 252)

    @State private var interaction = ForYouCardInteraction()
    @State private var hovering = false
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let item = card.mediaItem
        let shape = RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
        ZStack(alignment: .bottomLeading) {
            art
                .frame(width: Self.size.width, height: Self.size.height)
                .clipShape(shape)
            if treatment == .animeBreakout, let cutout = facts.cutout {
                // The subject rises out of the top edge only; sides and bottom
                // stay clipped to the card.
                CachedImage(url: cutout, contentMode: .fill, targetSize: Self.size,
                            focus: UnitPoint(x: 0.6, y: 0.35), diskOnly: true) {
                    Color.clear
                } failure: { Color.clear }
                    .frame(width: Self.size.width, height: Self.size.height)
                    .frame(height: Self.size.height + 44, alignment: .bottom)
                    .offset(y: hovering && !reduceMotion ? -4 : 0)
                    .mask(alignment: .bottom) {
                        RoundedRectangle(cornerRadius: Radius.card).frame(height: Self.size.height + 44)
                    }
                    .allowsHitTesting(false)
            }
            copy(item)
        }
        .frame(width: Self.size.width, height: Self.size.height, alignment: .bottomLeading)
        .overlay { shape.strokeBorder(Theme.ink.opacity(0.08), lineWidth: 1) }
        .scaleEffect(hovering && !reduceMotion ? 1.02 : 1)
        .animation(reduceMotion ? nil : .timingCurve(0.2, 0.8, 0.2, 1, duration: 0.24), value: hovering)
        .contentShape(shape)
        .onTapGesture { select(item, action: open) }
        .onHover { hovering = $0; interaction.hover($0, item: item) }
        .onScrollVisibilityChange(threshold: 0.5) { visible in
            interaction.visibility(visible, item: item, card: card, row: "spotlight", slot: 0)
        }
        .onDisappear { interaction.close(item) }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .fFocusRing(shape, isFocused: focused)
        .onKeyPress(.return) { select(item, action: open); return .handled }
        .onKeyPress(.space) { select(item, action: play); return .handled }
        .contextMenu { ForYouFeedbackMenu { interaction.feedback($0, item: item) } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel(item))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { select(item, action: open) }
    }

    private var art: some View {
        // B moves the picture left so the type title has the dark side.
        let focus: UnitPoint = treatment == .animeTypeTitle ? UnitPoint(x: 0.25, y: 0.4) : UnitPoint(x: 0.6, y: 0.35)
        return CachedImage(url: facts.backdrop, contentMode: .fill, targetSize: Self.size, focus: focus,
                           diskOnly: true) {
            HomeShimmer(corner: Radius.card)
        } failure: {
            HomeShimmer(corner: Radius.card)
        }
        .overlay {
            LinearGradient(stops: shadeStops, startPoint: .leading, endPoint: .trailing)
        }
        .offset(x: hovering && !reduceMotion ? 6 : 0, y: hovering && !reduceMotion ? 4 : 0)
    }

    private var shadeStops: [Gradient.Stop] {
        if treatment == .animeTypeTitle || treatment == .animeBreakout {
            return [.init(color: .clear, location: 0.42), .init(color: .black.opacity(0.72), location: 1)]
        }
        return [.init(color: .black.opacity(0.7), location: 0), .init(color: .clear, location: 0.58)]
    }

    @ViewBuilder
    private func copy(_ item: MediaItem) -> some View {
        switch treatment {
        case .animeTypeTitle:
            Text(item.name)
                .jbs(28, .bold)
                .tracking(-0.4)
                .foregroundStyle(Theme.ink)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
                .frame(maxWidth: 260, alignment: .trailing)
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        case .animeBreakout:
            titleArt(item, alignment: .bottomTrailing)
        case .filmTitleArt:
            titleArt(item, alignment: .bottomLeading)
        case .newEpisode:
            VStack(alignment: .leading, spacing: 0) {
                if let episode = facts.newEpisode {
                    Text("New · S\(episode.season) E\(episode.episode)")
                        .jbs(12, .semibold)
                        .monospacedDigit()
                        .foregroundStyle(Theme.canvas)
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background(Capsule().fill(Theme.ink))
                }
                Spacer(minLength: 0)
                titleArt(item, alignment: .bottomLeading, padded: false)
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    @ViewBuilder
    private func titleArt(_ item: MediaItem, alignment: Alignment, padded: Bool = true) -> some View {
        Group {
            if let logo = facts.logo {
                CachedImage(url: logo, contentMode: .fit, targetSize: CGSize(width: 240, height: 84), diskOnly: true) {
                    Color.clear
                } failure: {
                    Text(item.name).jbs(24, .bold).foregroundStyle(Theme.ink).lineLimit(2)
                }
                .frame(maxWidth: 240, maxHeight: 84, alignment: alignment)
            } else {
                Text(item.name).jbs(24, .bold).foregroundStyle(Theme.ink).lineLimit(2)
                    .frame(maxWidth: 260, alignment: alignment == .bottomTrailing ? .trailing : .leading)
            }
        }
        .padding(padded ? 24 : 0)
        .frame(maxWidth: .infinity, maxHeight: padded ? .infinity : nil, alignment: alignment)
    }

    private func accessibilityLabel(_ item: MediaItem) -> String {
        if let episode = facts.newEpisode { return "\(item.name), new episode, season \(episode.season) episode \(episode.episode)" }
        return item.name
    }

    private func select(_ item: MediaItem, action: (MediaItem) -> Void) {
        interaction.selected(item)
        action(item)
    }
}
