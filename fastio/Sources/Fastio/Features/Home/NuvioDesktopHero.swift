// DesktopHomeHeroFrame, HeroDesktopContentLayers and HomeHeroMetaRows,
// Nuvio Desktop 0.1.44-beta, GPL-3.0. Fastio adaptation, 2026-12-21.
import AppKit
import SwiftUI

struct NuvioDesktopHero: View {
    let entry: HomeHeroEntry
    let entries: [HomeHeroEntry]
    let index: Int
    let layout: NuvioHeroLayout
    let mode: MetaBackgroundMode
    let trailerID: String?
    let completed: () -> Void
    let finish: () -> Void
    let open: () -> Void
    let advance: (Int) -> Void
    var transition: HomeHeroTransition = .manual
    @Environment(\.railWidth) private var rail
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.layoutDirection) private var direction
    @Environment(\.homeScrollActivity) private var activity
    @FocusState private var focused: Bool
    @State private var trailerReady = false
    @State private var muted = true
    @GestureState private var drag: CGFloat = 0

    private var item: MediaItem { entry.item }
    private var scale: CGFloat { layout.scale }

    static func nextIndex(index: Int, count: Int, width: CGFloat, translation: CGFloat, velocity: CGFloat, rtl: Bool) -> Int? {
        guard count > 1, width > 0, abs(translation) > width * 0.16 || abs(velocity) > 300 else { return nil }
        let forward = (translation == 0 ? velocity : translation) < 0
        return (index + (forward == rtl ? -1 : 1) + count) % count
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Rectangle().fill(.clear)
                .contentShape(Rectangle())
                .onTapGesture(perform: open)
                .accessibilityHidden(true)
            copy
                .offset(x: reduced ? 0 : drag * 0.18)
                .padding(.leading, layout.horizontalPadding)
                .padding(.bottom, layout.verticalPadding)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            if entries.count > 1 { pager }
            toolbar
        }
        .frame(maxWidth: .infinity).frame(height: layout.heroHeight)
        .background(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                NuvioBackdrop(url: entry.artworkURL,
                              layout: layout, mode: mode, shift: reduced ? 0 : drag * 0.055,
                              transition: transition)
                if let trailerID { trailer(video: trailerID) }
            }
            .frame(width: layout.width, height: layout.backdropHeight, alignment: .topLeading)
        }
        .simultaneousGesture(swipe)
        .onChange(of: trailerID) { _, _ in if trailerReady { trailerReady = false } }
        .onKeyPress(.leftArrow) { move(-1) }
        .onKeyPress(.rightArrow) { move(1) }
    }

    private var copy: some View {
        let width = layout.contentWidth
        return VStack(alignment: .leading, spacing: 0) {
            Group {
                if let logo = item.logo, !logo.isEmpty {
                    TitleLogo(title: item.name, logo: logo,
                              box: CGSize(width: width * 0.74, height: 120 * scale),
                              titleSize: 48 * scale, alignment: .leading)
                } else {
                    Text(item.name).font(NuvioDesktop.font(48 * scale, .bold))
                        .lineLimit(3).lineSpacing(0).minimumScaleFactor(0.72)
                        .accessibilityAddTraits(.isHeader)
                }
            }
            .padding(.bottom, 12 * scale)
            .allowsHitTesting(false)
            NuvioHeroFacts(item: item, scale: scale, certification: item.ageRating,
                           status: item.status, language: item.language)
                .allowsHitTesting(false)
            if let summary = item.description, !summary.isEmpty {
                Text(summary).font(NuvioDesktop.font(16 * scale))
                    .lineSpacing(2 * scale)
                    .lineLimit(4).truncationMode(.tail).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 16 * scale).allowsHitTesting(false)
            }
            Button(action: open) {
                Text(NuvioText.string("View Details")).homeLabel(.title, scale: scale, weight: .bold)
                    .foregroundStyle(Theme.canvas)
                    .padding(.horizontal, 24 * scale).frame(minWidth: 144 * scale, minHeight: 48 * scale)
                    .background(Theme.ink, in: Capsule(style: .circular)).contentShape(Capsule(style: .circular))
            }
            .buttonStyle(.plain)
            .focusEffectDisabled().focused($focused)
            .fFocusRing(Capsule(style: .circular), isFocused: focused)
            .padding(.top, 24 * scale)
            .accessibilityLabel("View details for " + item.name)
            .accessibilityIdentifier("home-hero-details")
        }
        .foregroundStyle(Theme.ink)
        .frame(width: width, alignment: .leading)
    }

    private var toolbar: some View {
        HStack(spacing: 12 * scale) {
            if trailerID != nil, trailerReady {
                roundControl(muted ? "speaker.slash.fill" : "speaker.wave.2.fill", title: muted ? "Unmute" : "Mute") {
                    muted.toggle()
                }
            }
            NuvioHeroFullscreenAction(scale: scale)
        }
        .padding(.top, 32 * scale)
        .padding(.trailing, layout.horizontalPadding)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func roundControl(_ icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 18 * scale, weight: .medium))
                .frame(width: 48 * scale, height: 48 * scale)
                .foregroundStyle(Theme.ink)
                .background(Theme.raised.opacity(0.82), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain).accessibilityLabel(title).help(title)
    }

    private var pager: some View {
        HStack(spacing: 8 * scale) {
            ForEach(entries.indices, id: \.self) { position in
                let selected = position == index
                Button { advance(position) } label: {
                    Capsule(style: .circular).fill(Theme.ink)
                        .frame(width: (selected ? 32 : 8) * scale, height: 8 * scale)
                        .frame(height: 32 * scale)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(entries[position].item.name)
                .accessibilityValue("\(position + 1) of \(entries.count)")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help(entries[position].item.name)
            }
        }
        .animation(reduced ? nil : transition.animation(desktop: true), value: index)
        .padding(.trailing, layout.horizontalPadding)
        .padding(.bottom, 28 * scale)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
    }

    private func trailer(video: String) -> some View {
        HomeTrailerPlayer(videoID: video, muted: muted,
            onPlaying: { if trailerID == video && !trailerReady { trailerReady = true } },
            onCompleted: completed, onFinish: finish)
            .id(entry.id)
            .frame(width: layout.width + rail, height: layout.backdropHeight)
            .overlay { NuvioHeroGradients(color: Theme.canvas, scale: scale) }
            .mask(alignment: .bottom) {
                LinearGradient(stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black, location: max(0, 1 - (300 * scale) / layout.backdropHeight)),
                    .init(color: .clear, location: 1)
                ], startPoint: .top, endPoint: .bottom)
            }
            .offset(x: -rail)
            .opacity(trailerReady ? 1 : 0)
            .animation(NuvioDesktop.standard(220, reduced: reduced), value: trailerReady)
            .allowsHitTesting(false).accessibilityHidden(true)
    }

    private var swipe: some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { _ in activity?.directInput() }
            .updating($drag) { value, state, _ in
                guard !reduced, abs(value.translation.width) > abs(value.translation.height) else { return }
                state = min(layout.width, max(-layout.width, value.translation.width))
            }
            .onEnded { value in
                guard abs(value.translation.width) > abs(value.translation.height),
                      let next = Self.nextIndex(index: index, count: entries.count, width: layout.width,
                          translation: value.translation.width, velocity: value.velocity.width,
                          rtl: direction == .rightToLeft) else { return }
                advance(next)
            }
    }

    private func move(_ step: Int) -> KeyPress.Result {
        guard entries.count > 1 else { return .ignored }
        let offset = direction == .rightToLeft ? -step : step
        advance((entries.count + index + offset) % entries.count)
        return .handled
    }
}

struct NuvioHeroGradients: View {
    let color: Color
    let scale: CGFloat

    var body: some View {
        ZStack(alignment: .top) {
            LinearGradient(stops: [
                .init(color: color.opacity(0.96), location: 0),
                .init(color: color.opacity(0.90), location: 0.08),
                .init(color: color.opacity(0.76), location: 0.16),
                .init(color: color.opacity(0.54), location: 0.26),
                .init(color: color.opacity(0.30), location: 0.36),
                .init(color: color.opacity(0.12), location: 0.46),
                .init(color: .clear, location: 0.54)
            ], startPoint: .leading, endPoint: .trailing)
            LinearGradient(colors: [color.opacity(0.82), .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: 160 * scale)
        }
        .allowsHitTesting(false)
    }
}

struct NuvioHeroFacts: View {
    let item: MediaItem
    let scale: CGFloat
    var certification: String?
    var status: String?
    var language: String?
    var showRating = true

    private var fields: [String] {
        [item.type == .tv ? "TV" : item.type.rawValue.capitalized,
         item.genres?.first, DetailFormatting.runtimeLabel(item.runtime), DetailFormatting.releaseLine(item)]
            .compactMap { $0 }.filter { !$0.isEmpty }
    }

    var body: some View {
        let primary = item.type == .movie && certification == nil && status == nil
        let rating = showRating && (item.rating ?? 0) > 0
        return VStack(alignment: .leading, spacing: 8 * scale) {
            HStack(spacing: 8 * scale) {
                ForEach(Array(fields.enumerated()), id: \.offset) { position, field in
                    if position != 0 { separator }
                    Text(field)
                }
                if primary && rating { separator; imdb }
            }
            if (!primary && rating) || certification != nil || status != nil || language != nil {
                HStack(spacing: 8 * scale) {
                    if certification != nil || status != nil {
                        HStack(spacing: 8 * scale) {
                            if let certification { Text(certification) }
                            if let status { Text(status.uppercased()) }
                        }
                        .padding(.horizontal, 7 * scale).padding(.vertical, 3 * scale)
                        .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.ink.opacity(0.5)) }
                    }
                    if !primary && rating {
                        if certification != nil || status != nil { separator }
                        imdb
                    }
                    if let language {
                        if (!primary && rating) || certification != nil || status != nil { separator }
                        Text(language.uppercased())
                    }
                }
            }
        }
        .font(NuvioDesktop.font(14 * scale, .semibold))
        .lineLimit(1).foregroundStyle(Theme.ink)
        .accessibilityElement(children: .combine)
    }

    private var separator: some View {
        Circle().fill(Theme.ink.opacity(0.7)).frame(width: 4 * scale, height: 4 * scale).accessibilityHidden(true)
    }

    private var imdb: some View {
        HStack(spacing: 5 * scale) {
            NuvioIMDbBadge(scale: scale)
            Text(String(format: "%.1f", item.rating ?? 0)).foregroundStyle(Color(hex: "F5C518"))
        }
    }
}
