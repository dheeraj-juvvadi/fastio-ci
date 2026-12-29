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
    var shelfEffects: HomeShelfArtwork.Effects? = nil
    @State private var recsInteraction = ForYouCardInteraction()
    @Environment(\.screenIsActive) private var screenIsActive

    @Environment(\.catalogCardStyle) private var style
    @State private var hovering = false
    @FocusState private var focused: Bool

    @Environment(\.nuvioDesktopScale) private var desktopScale
    @Environment(\.nuvioBrowseGrid) private var browseGrid
    private var gridLabels: Bool { browseGrid && Theme.isNuvio && desktopScale != nil }
    private var titleFont: Font {
        guard let dp = desktopScale else { return .jbs(13, .semibold) }
        return gridLabels ? NuvioDesktop.font(16 * dp, .semibold) : NuvioDesktop.font(14 * dp)
    }
    private var subtitleFont: Font {
        guard let dp = desktopScale else { return .jbs(12) }
        return gridLabels ? NuvioDesktop.font(14 * dp) : NuvioHomeType.year.font(scale: dp)
    }
    private var metrics: NuvioPosterMetrics { NuvioPosterMetrics(style: style, scale: desktopScale) }
    private var spacing: CGFloat { desktopScale.map { 6 * $0 } ?? 8 }
    private var landscape: Bool { desktopScale != nil && style.shape == .landscape }
    private var subtitle: String? {
        if let detailLine { return detailLine }
        guard metrics.detail else { return nil }
        return homeFormatRelease(item.releaseInfo, year: item.year)
    }

    /// Hover and keyboard focus share one style (spec §5/§7): the ink outline
    /// and the 4 pt lift apply to the artwork only, so the title never moves.
    private var isFocused: Bool { rowFocus?.wrappedValue == (focusID ?? item.id) || focused }

    /// Poster Customization (Appearance › Poster Customization) drives every
    /// card, but rails that pass an explicit width keep their own size.
    private var cardWidth: CGFloat { width ?? (desktopScale == nil ? style.width : metrics.size.width) }
    private var cardAspect: CGFloat { landscape ? 1.77 : style.shape.aspect }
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
        // Most shelves have no impressions to report. Do not install a
        // per-poster scroll geometry reader just to discard every event.
        if let recommendation {
            card.onScrollVisibilityChange(threshold: 0.5) { visible in
                recsInteraction.visibility(visible, active: screenIsActive, item: item, card: recommendation,
                                           row: recommendationRow, slot: recommendationSlot)
            }
        } else {
            card
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: spacing) {
            surface
                .focusable()
                .focusEffectDisabled()
                .modifier(HomeCardFocus(rowFocus: rowFocus, localFocus: $focused, id: focusID ?? item.id))
                .onTapGesture { select(onOpenDetails) }
                .onKeyPress(.return) { select(onOpenDetails); return .handled }
                .onKeyPress(.space) { select(onPlay ?? onOpenDetails); return .handled }
                .nuvioSecondary(hovered: hovering, focused: isFocused, radius: metrics.radius) {
                    .poster(item, landscape: landscape, diskOnly: recommendation != nil)
                }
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
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { select(onOpenDetails) }

            if style.artSource != .pictorium, style.labels != .never {
                Text(item.name)
                    .font(titleFont)
                    .foregroundStyle(Theme.ink)
                    .lineLimit(gridLabels ? 2 : 1)
                    .frame(width: cardWidth, alignment: .leading)
                    .opacity(showsTitle ? 1 : 0)
                    .accessibilityHidden(!showsTitle)
            }

            if style.artSource != .pictorium, let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(subtitleFont)
                    .tracking(gridLabels ? 0 : NuvioHomeType.year.tracking * (desktopScale ?? 0))
                    .foregroundStyle(Theme.ink3)
                    .lineLimit(1)
                    .frame(width: cardWidth, alignment: .leading)
                    .opacity(desktopScale == nil || showsTitle ? 1 : 0)
            }
        }
        .onHomeHover {
            if hovering != $0 { hovering = $0 }
            if screenIsActive { recsInteraction.hover($0, item: item) }
        }
        .onChange(of: screenIsActive) { _, active in
            if let recommendation {
                recsInteraction.activity(active, item: item, card: recommendation, row: recommendationRow, slot: recommendationSlot)
            } else if !active { recsInteraction.close(item) }
        }
        .onDisappear {
            recsInteraction.close(item)
            shelfEffects?.raise(recommendationSlot, false)
        }
        .environment(\.artContext, true)
    }

    @ViewBuilder private var surface: some View {
        if let shelfEffects {
            // Keep the real focus, menu, preview, title and impression target.
            // Only the still is painted by the shared backing layer.
            let focused = isFocused || highlighted
            Color.clear
                .frame(width: cardWidth, height: cardHeight)
                .contentShape(cardShape)
                .overlay {
                    if focused && (desktopScale == nil || NuvioInputState.shared.keyboard) {
                        cardShape.inset(by: -3.5)
                            .stroke(desktopScale == nil ? AnyShapeStyle(Theme.ink) : AnyShapeStyle(Theme.accentFill), lineWidth: 2)
                            .allowsHitTesting(false)
                    }
                    if let desktopScale {
                        NuvioPosterBadge(item: item, showLibrary: style.showLibraryBadge, scale: desktopScale)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    }
                    if recommendation == nil && hovering && (onOpenDetails != nil || onPlay != nil) {
                        Color.clear.posterPreview(item: item, hovered: true, preferences: style.previews,
                                                  profile: Settings.shared.activeProfileID,
                                                  onOpen: { select(onOpenDetails ?? onPlay) })
                            .clipShape(cardShape)
                            .scaleEffect(shelfEffects.scale)
                    }
                }
                .onChange(of: hovering || (desktopScale == nil && focused)) { _, value in shelfEffects.raise(recommendationSlot, value) }
                .onContinuousHover { phase in
                    guard hovering else { return }
                    switch phase {
                    case .active(let point): shelfEffects.lean(recommendationSlot, point)
                    case .ended: shelfEffects.lean(recommendationSlot, nil)
                    }
                }
        } else {
            let picture = presentedArtwork
                .frame(width: cardWidth, height: cardHeight)
                .overlay(alignment: .bottomLeading) { landscapeLabel }
                .clipShape(cardShape)
                .overlay(alignment: desktopScale == nil ? .topTrailing : .topLeading) { badge }
                .overlay(alignment: .topTrailing) {
                    if let desktopScale {
                        NuvioPosterBadge(item: item, showLibrary: style.showLibraryBadge, scale: desktopScale)
                    }
                }
                .contentShape(cardShape)
            if desktopScale != nil {
                picture.artLift(cardShape, hovering: hovering, focused: isFocused || highlighted, surface: .posters)
            } else {
                picture
                    .posterTilt(cardShape, maxDegrees: 3, size: CGSize(width: cardWidth, height: cardHeight))
                    .artLift(cardShape, hovering: hovering, focused: isFocused || highlighted, surface: .posters)
            }
        }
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
            styledArtwork
                .frame(width: cardWidth, height: cardHeight)
                .posterPreview(item: item, hovered: hovering && (onOpenDetails != nil || onPlay != nil),
                               preferences: style.previews, profile: Settings.shared.activeProfileID,
                               onOpen: { select(onOpenDetails ?? onPlay) })
        }
    }

    @ViewBuilder private var styledArtwork: some View {
        if style.templateRevision != nil && !(landscape && style.alwaysShowLandscapeClearlogo) {
            artwork.customPoster(for: item, shape: style.shape, size: CGSize(width: cardWidth, height: cardHeight))
        } else { artwork }
    }

    private var recommendationPlaceholder: some View {
        Theme.raised.overlay {
            if !showsTitle {
                Text(item.name).font(FFont.body.weight(.semibold))
                    .multilineTextAlignment(.center).padding(12)
            }
        }
    }

    private var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: style.shape == .circle ? cardWidth / 2 : metrics.radius,
                         style: style.shape == .circle || desktopScale != nil ? .circular : .continuous)
    }

    @ViewBuilder private var landscapeLabel: some View {
        if landscape && (style.alwaysShowLandscapeClearlogo || (item.background != nil && style.templateRevision == nil)) {
            let dp = desktopScale ?? 1
            ZStack(alignment: .bottomLeading) {
                LinearGradient(colors: [.clear, .black.opacity(0.74)], startPoint: .top, endPoint: .bottom)
                    .frame(height: cardHeight * 0.54)
                if let logo = item.logo.flatMap(URL.init(string:)) {
                    CachedImage(url: logo, contentMode: .fit, targetSize: CGSize(width: 128 * dp, height: 34 * dp)) {
                        Color.clear
                    } failure: {
                        Text(item.name).font(NuvioDesktop.font(13 * dp, .semibold)).lineLimit(1)
                    }
                    .frame(width: min(cardWidth * 0.65, 128 * dp), height: 34 * dp, alignment: .bottomLeading)
                    .padding(10 * dp)
                } else if style.labels != .never {
                    Text(item.name).font(NuvioDesktop.font(13 * dp, .semibold))
                        .foregroundStyle(Theme.ink).lineLimit(1)
                        .padding(10 * dp)
                }
            }
            .allowsHitTesting(false)
        }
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
        let source = landscape ? (item.background ?? item.poster) : (item.poster ?? item.background)
        let fallbackURL = source.flatMap(URL.init(string:))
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
