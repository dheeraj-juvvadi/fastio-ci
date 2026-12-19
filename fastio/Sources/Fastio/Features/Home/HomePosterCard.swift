import FastioRecsBridge
import SwiftUI

// MARK: - Shimmer placeholder
//
// Local stand-in for upstream's `Skeleton`/`Shimmer` (core/ui/Shimmer.kt):
// a flat surface.

struct HomeShimmer: View {
    var corner: CGFloat = Radius.card

    /// Still. Posters fade in over it, so motion here only cost frames: the
    /// sweeping version redrew every placeholder 30 times a second.
    var body: some View {
        RoundedRectangle(cornerRadius: corner, style: .continuous).fill(Theme.backgroundElevated)
    }
}

// MARK: - Poster card
//
// 1:1 port of `HomePosterCard.kt` -> `NuvioPosterCard` (ShelfComponents.kt).
// Base width 126pt (`DefaultPosterCardWidthDp`), corner radius 12pt
// (`DefaultPosterCardCornerRadiusDp`), aspect ratio 0.675 (poster), title
// beneath in `bodyMedium` (14pt) with an optional `labelSmall` (12pt) line.

struct HomePosterCard: View {
    let item: MediaItem
    /// nil follows Poster Customization; rails pass an explicit size.
    var width: CGFloat? = nil
    var detailLine: String? = nil
    var highlighted: Bool = false
    var onOpenDetails: ((MediaItem) -> Void)? = nil
    var onPlay: ((MediaItem) -> Void)? = nil
    var rowFocus: FocusState<String?>.Binding? = nil
    var focusID: String? = nil
    var recommendation: RecsPage.Card? = nil
    var recommendationRow = ""
    var recommendationSlot = 0
    @State private var recsInteraction = ForYouCardInteraction()
    @Environment(\.screenIsActive) private var screenIsActive

    @ObservedObject private var settings = Settings.shared
    @State private var hovering = false
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // v2 posters: 168×252, radius 6, title 13 semibold beneath.
    private let spacing: CGFloat = 8

    /// Hover and keyboard focus share one style (spec §5/§7): the ink outline
    /// and the 4 pt lift apply to the artwork only, so the title never moves.
    private var isFocused: Bool { rowFocus?.wrappedValue == (focusID ?? item.id) || focused }

    /// Poster Customization (Appearance › Poster Customization) drives every
    /// card, but rails that pass an explicit width keep their own size.
    private var style: PosterCustomization { settings.posters }
    private var cardWidth: CGFloat { width ?? style.width }
    private var cardAspect: CGFloat { style.shape.aspect }
    private var cardHeight: CGFloat { cardWidth / cardAspect }
    private var showsTitle: Bool {
        guard style.artSource != .pictorium else { return false }
        switch style.labels {
        case .always: return true
        case .hover: return hovering
        case .never: return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            presentedArtwork
                .frame(width: cardWidth, height: cardHeight)
                .clipShape(artworkShape)
                .overlay(alignment: .topTrailing) { badge }
                .contentShape(artworkShape)
                .posterTilt(artworkShape, maxDegrees: 3)
                .artLift(cardShape, hovering: hovering, focused: isFocused || highlighted, surface: .posters)
                .focusable()
                .focusEffectDisabled()
                .modifier(HomeCardFocus(rowFocus: rowFocus, localFocus: $focused, id: focusID ?? item.id))
                .onTapGesture { select(onOpenDetails) }
                .onKeyPress(.return) { select(onOpenDetails); return .handled }
                .onKeyPress(.space) { select(onPlay ?? onOpenDetails); return .handled }
                .contextMenu {
                    Button("Play") { select(onPlay ?? onOpenDetails) }
                    Button("Details") { select(onOpenDetails) }
                    if recommendation != nil {
                        Divider()
                        ForYouFeedbackMenu { recsInteraction.feedback($0, item: item) }
                    }
                    Button("Mark watched") {
                        WatchHistory.shared.setWatched(true, itemID: item.id, mediaType: item.type,
                                                       title: item.name, poster: item.poster)
                    }
                    Button(LibraryStore.shared.isSaved(id: item.id, type: item.type.rawValue)
                           ? "Remove from library" : "Add to library") { _ = LibraryStore.shared.toggle(item) }
                }
                .accessibilityLabel(item.name)

            if showsTitle {
                Text(item.name)
                    .jbs(13, .semibold)
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                    .frame(width: cardWidth, alignment: .leading)
            }

            if style.artSource != .pictorium, let detailLine, !detailLine.isEmpty {
                Text(detailLine)
                    .jbs(12, .regular)
                    .foregroundStyle(Theme.ink3)
                    .lineLimit(1)
                    .frame(width: cardWidth, alignment: .leading)
            }
        }
        .onHover {
            if hovering != $0 { hovering = $0 }
            if screenIsActive { recsInteraction.hover($0, item: item) }
        }
        .onScrollVisibilityChange(threshold: 0.5) { visible in
            if let recommendation {
                recsInteraction.visibility(visible, active: screenIsActive, item: item, card: recommendation,
                                           row: recommendationRow, slot: recommendationSlot)
            }
        }
        .onChange(of: screenIsActive) { _, active in
            if let recommendation {
                recsInteraction.activity(active, item: item, card: recommendation, row: recommendationRow, slot: recommendationSlot)
            } else if !active { recsInteraction.close(item) }
        }
        .onDisappear { recsInteraction.close(item) }
        .environment(\.artContext, true)
    }

    private func select(_ action: ((MediaItem) -> Void)?) {
        if recommendation != nil { recsInteraction.selected(item) }
        action?(item)
    }

    @ViewBuilder private var presentedArtwork: some View {
        if recommendation != nil {
            CachedImage(url: item.poster.flatMap(URL.init(string:)),
                        targetSize: CGSize(width: cardWidth, height: cardHeight), diskOnly: true) {
                recommendationPlaceholder
            } failure: { recommendationPlaceholder }
        } else {
            artwork.customPoster(for: item, shape: style.shape, size: CGSize(width: cardWidth, height: cardHeight))
                .frame(width: cardWidth, height: cardHeight)
                .posterPreview(item: item, hovered: hovering && (onOpenDetails != nil || onPlay != nil),
                               preferences: style.previews, profile: settings.activeProfileID)
        }
    }

    private var recommendationPlaceholder: some View {
        Theme.raised.overlay {
            if !showsTitle {
                Text(item.name).font(FFont.body.weight(.semibold))
                    .multilineTextAlignment(.center).padding(12)
            }
        }
    }

    private var artworkShape: AnyShape { AnyShape(cardShape) }
    private var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: style.shape == .circle ? cardWidth / 2 : Radius.artwork,
                         style: style.shape == .circle ? .circular : .continuous)
    }

    @ViewBuilder
    private var badge: some View {
        if let text = badgeText {
            Text(text)
                .jbs(10, .semibold)
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .fGlass(Capsule(), style: .clear)
                .padding(6)
        }
    }

    private var badgeText: String? {
        switch style.badgeSource {
        case .none:
            return nil
        case .rating:
            return item.rating.map { String(format: "%.1f", $0) }
        case .year:
            return item.year.map(String.init)
        case .ratingAndYear:
            switch (item.rating, item.year) {
            case let (rating?, year?): return "\(String(format: "%.1f", rating)) · \(year)"
            case let (rating?, nil): return String(format: "%.1f", rating)
            case let (nil, year?): return String(year)
            case (nil, nil): return nil
            }
        }
    }

    @ViewBuilder
    private var artwork: some View {
        let fallbackURL = (item.poster ?? item.background).flatMap(URL.init(string:))
        if style.artSource == .pictorium {
            PictoriumPosterArt(
                item: item,
                fallbackURL: fallbackURL,
                targetSize: CGSize(width: cardWidth, height: cardHeight),
                instance: style.pictoriumInstance,
                language: EnrichmentStore.shared.settings.tmdbLanguage
            )
        } else if let url = fallbackURL {
            CachedImage(
                url: url,
                contentMode: .fill,
                targetSize: CGSize(width: cardWidth, height: cardHeight),
                placeholder: { HomeShimmer(corner: Radius.artwork) },
                failure: { fallback }
            )
        } else {
            fallback
        }
    }

    private var fallback: some View {
        ZStack {
            Rectangle().fill(Theme.raised)
            Text(item.name)
                .jbs(13, .regular)
                .foregroundStyle(Theme.ink3)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .padding(.horizontal, 10)
        }
    }
}
