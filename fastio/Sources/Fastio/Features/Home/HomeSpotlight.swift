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

/// Preserve media kind in focus and scroll identifiers. TMDB uses the same
/// number space for films and series.
struct HomeSpotlightPick {
    let card: RecsPage.Card
    let facts: HomeSpotlightFacts
    let treatment: HomeSpotlightTreatment

    var focusID: String { "\(HomeSpotlightLayout.rowID)/\(card.id.kind.rawValue)/\(card.id.tmdb)" }

    @MainActor static func visible(_ cards: [RecsPage.Card]) -> [Self] {
        guard !cards.isEmpty else { return [] }
        let home = Settings.shared.home
        return eligible(cards, known: home.seriesMetadata, history: WatchHistory.shared.entries,
                        identities: ForYouHost.shared.identities, now: .now, hideUnreleased: home.hideUnreleased)
    }

    static func eligible(_ cards: [RecsPage.Card], known: [String: MediaItem], history: [WatchHistoryEntry],
                         identities: ForYouSpotlightIdentity, now: Date, hideUnreleased: Bool = false) -> [Self] {
        cards.compactMap { card in
            guard !hideUnreleased || card.template != "coming-soon" else { return nil }
            let series = identities.series(for: card, in: known).map { [$0] } ?? []
            let facts = HomeSpotlightFacts.from(card: card, known: series, history: history,
                                                now: now, identities: identities)
            guard let treatment = facts.treatment else { return nil }
            return Self(card: card, facts: facts, treatment: treatment)
        }
    }
}

/// A partial fifth cover invites horizontal scrolling. Shorter collections
/// share the available width instead of leaving an empty half-shelf.
struct HomeSpotlightLayout: Equatable {
    static let rowID = "for-you/spotlight"
    static let gap: CGFloat = 14
    let size: CGSize
    let panorama: Bool
    let inset: CGFloat
    let logoSize: CGSize

    init(width: CGFloat, padding: CGFloat, count: Int) {
        let available = width.isFinite && width > 2 * padding ? width - 2 * padding : 900
        let full = max(1, ((available + Self.gap) / 288).rounded(.down))
        let columns = CGFloat(max(1, count))
        let slots = columns <= full ? columns : full + 0.34
        let card = max(1, ((available + Self.gap) / slots - Self.gap).rounded(.down))
        panorama = card > 720
        size = CGSize(width: card, height: min(252, (card * 9 / 16).rounded()))
        inset = min(28, max(12, (card * 0.048).rounded()))
        logoSize = CGSize(width: min(260, (card * 0.48).rounded()), height: min(86, (size.height * 0.35).rounded()))
    }
}

struct HomeSpotlightCard: View {
    let pick: HomeSpotlightPick
    let layout: HomeSpotlightLayout
    let slot: Int
    let rowFocus: FocusState<String?>.Binding
    let open: (MediaItem) -> Void
    let play: (MediaItem) -> Void

    private var card: RecsPage.Card { pick.card }
    private var facts: HomeSpotlightFacts { pick.facts }
    private var treatment: HomeSpotlightTreatment { pick.treatment }
    private var size: CGSize { layout.size }
    private var isAnime: Bool { treatment == .animeTypeTitle || treatment == .animeBreakout }
    private var artWidth: CGFloat { layout.panorama ? min(size.width * 0.77, size.height * 3.4) : size.width }
    private var artSize: CGSize { CGSize(width: artWidth, height: size.height) }

    @State private var interaction = ForYouCardInteraction()
    @State private var hovering = false
    @Environment(\.screenIsActive) private var active
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let item = card.mediaItem
        let shape = RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
        ZStack(alignment: .bottomLeading) {
            art
                .frame(width: size.width, height: size.height, alignment: isAnime ? .leading : .trailing)
                .background(Color.black.opacity(0.72))
                .clipShape(shape)
            if treatment == .animeBreakout, let cutout = facts.cutout {
                // The subject rises out of the top edge only; sides and bottom
                // stay clipped to the card.
                CachedImage(url: cutout, contentMode: .fill, targetSize: artSize,
                            focus: UnitPoint(x: 0.6, y: 0.35), diskOnly: true) {
                    Color.clear
                } failure: { Color.clear }
                    .frame(width: artWidth, height: size.height)
                    .offset(y: hovering && !reduceMotion ? -3 : 0)
                    .mask(alignment: .bottom) {
                        RoundedRectangle(cornerRadius: Radius.card).frame(height: size.height + 16)
                    }
                    .allowsHitTesting(false)
            }
            copy(item)
        }
        .frame(width: size.width, height: size.height, alignment: .bottomLeading)
        .overlay { shape.strokeBorder(Theme.ink.opacity(0.08), lineWidth: 1) }
        .scaleEffect(hovering && !reduceMotion && !layout.panorama ? 1.015 : 1)
        .animation(reduceMotion ? nil : .timingCurve(0.2, 0.8, 0.2, 1, duration: 0.24), value: hovering)
        .contentShape(shape)
        .onTapGesture { select(item, action: open) }
        .onHomeHover { inside in
            if hovering != inside { hovering = inside }
            if active { interaction.hover(inside, item: item) }
        }
        .onScrollVisibilityChange(threshold: 0.5) { visible in
            interaction.visibility(visible, active: active, item: item, card: card, row: "spotlight", slot: slot)
        }
        .onChange(of: active) { _, active in
            interaction.activity(active, item: item, card: card, row: "spotlight", slot: slot)
        }
        .onDisappear { interaction.close(item) }
        .focusable()
        .focused(rowFocus, equals: pick.focusID)
        .focusEffectDisabled()
        .fFocusRing(shape, isFocused: rowFocus.wrappedValue == pick.focusID)
        .onKeyPress(.return) { select(item, action: open); return .handled }
        .onKeyPress(.space) { select(item, action: play); return .handled }
        .contextMenu { ForYouFeedbackMenu { interaction.feedback($0, item: item) } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel(item))
        .accessibilityIdentifier(pick.focusID)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { select(item, action: open) }
    }

    private var art: some View {
        // B moves the picture left so the type title has the dark side.
        let focus: UnitPoint = treatment == .animeTypeTitle ? UnitPoint(x: 0.25, y: 0.4) : UnitPoint(x: 0.6, y: 0.35)
        return CachedImage(url: facts.backdrop, contentMode: .fill, targetSize: artSize, focus: focus,
                           diskOnly: true) {
            HomeShimmer(corner: Radius.card)
        } failure: {
            HomeShimmer(corner: Radius.card)
        }
        .frame(width: artWidth, height: size.height)
        .overlay {
            LinearGradient(stops: shadeStops, startPoint: .leading, endPoint: .trailing)
        }
        .mask {
            if layout.panorama {
                LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.36)],
                               startPoint: isAnime ? .trailing : .leading, endPoint: isAnime ? .leading : .trailing)
            } else {
                Color.black
            }
        }
    }

    private var shadeStops: [Gradient.Stop] {
        if layout.panorama { return [.init(color: .clear, location: 0), .init(color: .clear, location: 1)] }
        if isAnime {
            return [.init(color: .clear, location: 0.42), .init(color: .black.opacity(0.72), location: 1)]
        }
        return [.init(color: .black.opacity(0.7), location: 0), .init(color: .clear, location: 0.58)]
    }

    @ViewBuilder
    private func copy(_ item: MediaItem) -> some View {
        switch treatment {
        case .animeTypeTitle:
            Text(item.name)
                .jbs(min(28, max(18, size.width * 0.065)), .bold)
                .tracking(-0.4)
                .foregroundStyle(Theme.ink)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
                .minimumScaleFactor(0.72)
                .frame(maxWidth: min(300, size.width * 0.55), alignment: .trailing)
                .padding(layout.inset)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        case .animeBreakout:
            titleArt(item, alignment: .bottomTrailing)
        case .filmTitleArt:
            titleArt(item, alignment: .bottomLeading)
        case .newEpisode:
            VStack(alignment: .leading, spacing: 0) {
                if let episode = facts.newEpisode {
                    Text("New · S\(episode.season) E\(episode.episode)")
                        .jbs(11, .semibold)
                        .monospacedDigit()
                        .foregroundStyle(Theme.canvas)
                        .padding(.horizontal, 9)
                        .frame(height: 22)
                        .background(Capsule().fill(Theme.ink))
                }
                Spacer(minLength: 0)
                titleArt(item, alignment: .bottomLeading, padded: false)
            }
            .padding(layout.inset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    @ViewBuilder
    private func titleArt(_ item: MediaItem, alignment: Alignment, padded: Bool = true) -> some View {
        // The same title renderer as the hero trims transparent borders,
        // handles dark marks and respects the profile's title preference.
        TitleLogo(title: item.name, logo: facts.logo?.absoluteString, box: layout.logoSize,
                  titleSize: 21, alignment: alignment, diskOnly: true)
            .padding(padded ? layout.inset : 0)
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
