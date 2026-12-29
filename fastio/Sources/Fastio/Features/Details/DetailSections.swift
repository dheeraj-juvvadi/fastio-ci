import SwiftUI

struct MetaSectionHeader: View {
    let title: String
    var count: Int? = nil
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil
    @Environment(\.nuvioDesktopScale) private var scale
    @Environment(\.nuvioDetailTabbed) private var tabbed

    var body: some View {
        if !tabbed || action != nil {
            titleRow
        }
    }

    private var titleRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(NuvioText.string(title))
                .font(scale.map { NuvioDesktop.font(18 * $0, .semibold) } ?? .system(size: 20, weight: .semibold))
                .tracking(scale == nil ? -0.4 : 0)
                .foregroundStyle(DetailPalette.ink)
                .accessibilityAddTraits(.isHeader)
            if scale == nil, let count, count > 0 {
                Text("\(count)").font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(DetailPalette.muted)
            }
            Spacer(minLength: 8)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.plain)
                    .font(.system(size: 13))
                    .foregroundStyle(DetailPalette.secondary)
            }
        }
        .frame(minHeight: 32, alignment: .leading)
    }
}

struct DetailCardGrid<Card: View, Item: Identifiable>: View {
    let title: String
    let items: [Item]
    let columns: Int
    var initialLimit: Int? = nil
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil
    var desktopKind: NuvioDetailRailMetrics.Kind = .posters
    @ViewBuilder let card: (Item) -> Card
    @State private var expanded = false
    @Environment(\.nuvioDesktopScale) private var desktopScale
    @Environment(\.nuvioDetailWidth) private var available
    @Environment(\.catalogCardStyle) private var posters

    var body: some View {
        if let scale = desktopScale, available > 0 {
            let style = NuvioDetailRailMetrics(kind: desktopKind, available: available, scale: scale, poster: posters)
            VStack(alignment: .leading, spacing: 12 * scale) {
                MetaSectionHeader(title: title, actionTitle: actionTitle, action: action)
                NuvioDetailRail(scale: scale, spacing: style.spacing, height: style.height) {
                    ForEach(items.indices, id: \.self) { index in
                        card(items[index]).frame(width: style.width, alignment: .top)
                    }
                }
                .environment(\.nuvioDetailRail, style)
            }
        } else {
            grid
        }
    }

    private var grid: some View {
        let limit = expanded ? items.count : initialLimit ?? items.count
        let canExpand = initialLimit.map { $0 < items.count } ?? false
        return VStack(alignment: .leading, spacing: 16) {
            if canExpand {
                MetaSectionHeader(title: title, count: items.count, actionTitle: expanded ? "Show less" : "Show all") {
                    expanded.toggle()
                }
            } else {
                MetaSectionHeader(title: title, count: items.count, actionTitle: actionTitle, action: action)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16, alignment: .topLeading),
                                     count: max(1, columns)), alignment: .leading, spacing: 24) {
                ForEach(items.prefix(limit), content: card)
            }
        }
    }
}

struct DetailMediaCard: View {
    let title: String
    var subtitle: String? = nil
    let url: URL?
    let ratio: CGFloat
    var placeholder: String? = nil
    var isTrailer = false
    var fallbackURL: URL? = nil
    var media: MediaItem? = nil
    let action: () -> Void
    @State private var hovering = false
    @FocusState private var focused: Bool
    @Environment(\.nuvioDetailRail) private var desktopStyle

    var body: some View {
        if let style = desktopStyle {
            if let media, style.kind == .posters {
                HomePosterCard(item: media, width: style.width, onOpenDetails: { _ in action() })
            } else {
                desktop(style)
            }
        } else {
            legacy
        }
    }

    private func desktop(_ style: NuvioDetailRailMetrics) -> some View {
        let cast = style.kind == .cast
        let shape = RoundedRectangle(cornerRadius: style.radius, style: .circular)
        return Button(action: action) {
            VStack(alignment: cast ? .center : .leading, spacing: 8 * style.scale) {
                CachedImage(url: url, targetSize: style.thumbnail, focus: UnitPoint(x: 0.5, y: cast ? 0.2 : 0.5)) {
                    Theme.raised
                } failure: {
                    if cast {
                        Theme.raised.overlay {
                            Text(NuvioDetailRailMetrics.initials(title))
                                .font(NuvioDesktop.font(16 * style.scale, .bold))
                                .foregroundStyle(Theme.ink3)
                        }
                    } else { fallback }
                }
                .frame(width: style.thumbnail.width, height: style.thumbnail.height)
                .overlay {
                    if isTrailer {
                        Image(systemName: "play.fill").font(.system(size: 16 * style.scale))
                            .foregroundStyle(.white).frame(width: 44 * style.scale, height: 44 * style.scale)
                            .background(.black.opacity(0.52), in: Circle())
                    }
                }
                .clipShape(shape)
                .artLift(shape, hovering: hovering, focused: focused, surface: cast ? .cast : .trailers)
                Text(title).font(NuvioDesktop.font(style.title)).foregroundStyle(Theme.ink)
                    .lineLimit(cast ? 1 : 2)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(NuvioDesktop.font(style.detail))
                        .foregroundStyle(Theme.ink3).lineLimit(1)
                }
            }
            .frame(width: style.width, alignment: cast ? .top : .topLeading)
            .multilineTextAlignment(cast ? .center : .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).focused($focused).focusEffectDisabled()
        .onKeyPress(.return) { action(); return .handled }
        .onHomeHover { if hovering != $0 { hovering = $0 } }
        .help(title)
    }

    private var legacy: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                Color.clear.aspectRatio(ratio, contentMode: .fit)
                    .overlay {
                        if let media {
                            artwork.customPoster(for: media, on: .details, size: CGSize(width: 160, height: 240))
                        } else {
                            artwork
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if isTrailer {
                            Image(systemName: "play.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 28, height: 28)
                                .background(.black.opacity(0.65), in: Circle())
                                .padding(8)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(.white.opacity(hovering ? 0.22 : 0.07))
                    }
                    .fFocusRing(RoundedRectangle(cornerRadius: 12), isFocused: focused)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DetailPalette.ink)
                        .lineLimit(3)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(DetailPalette.secondary)
                            .lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focused)
        .focusEffectDisabled()
        .onHover { hovering = $0 }
        .help(title)
    }

    @ViewBuilder private var artwork: some View {
        if let url {
            CachedImage(url: url, contentMode: .fill,
                        targetSize: CGSize(width: isTrailer ? 320 : 160, height: (isTrailer ? 320 : 160) / ratio),
                        focus: UnitPoint(x: 0.5, y: 0.2),
                        placeholder: { fallback }, failure: { fallback })
        } else {
            fallback
        }
    }

    private var fallback: some View {
        DetailPalette.raised.overlay {
            if let fallbackURL {
                CachedImage(url: fallbackURL, contentMode: .fill,
                            targetSize: CGSize(width: 320, height: 180),
                            placeholder: { DetailPalette.raised }, failure: { DetailPalette.raised })
            } else if let placeholder {
                Text(placeholder).font(.system(size: 20, weight: .medium))
                    .foregroundStyle(DetailPalette.muted)
            }
        }
    }
}
