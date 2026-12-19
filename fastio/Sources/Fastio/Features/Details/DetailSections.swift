import SwiftUI

struct MetaSectionHeader: View {
    let title: String
    var count: Int? = nil
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title)
                .font(.system(size: 20, weight: .semibold)).tracking(-0.4)
                .foregroundStyle(DetailPalette.ink)
                .accessibilityAddTraits(.isHeader)
            if let count, count > 0 {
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
    @ViewBuilder let card: (Item) -> Card
    @State private var expanded = false

    var body: some View {
        let limit = expanded ? items.count : initialLimit ?? items.count
        let canExpand = initialLimit.map { $0 < items.count } ?? false
        VStack(alignment: .leading, spacing: 16) {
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

    var body: some View {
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
