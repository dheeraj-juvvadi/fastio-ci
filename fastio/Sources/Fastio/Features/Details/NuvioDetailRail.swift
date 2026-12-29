// Nuvio Desktop 0.1.44-beta, GPL-3.0. Adapted by Fastio, 2026-12-21.
// See fastio/Notices/NuvioDesktop. DetailCastSection.kt, DetailTrailersSection.kt,
// DetailSeriesContent.kt, ShelfRow.kt and DesktopScrollbar.desktop.kt.
import SwiftUI

struct NuvioDetailRailMetrics: Equatable {
    enum Kind: Equatable { case cast, trailers, posters }
    let kind: Kind
    let scale: CGFloat
    let width: CGFloat
    let thumbnail: CGSize
    let spacing: CGFloat
    let title: CGFloat
    let detail: CGFloat
    let radius: CGFloat

    init(kind: Kind, available: CGFloat, scale: CGFloat, poster: PosterCustomization) {
        self.kind = kind
        self.scale = scale
        let dp = available / scale
        switch kind {
        case .cast:
            let i = dp >= 1200 ? 3 : dp >= 840 ? 2 : dp >= 600 ? 1 : 0
            let size: CGFloat = [80, 85, 90, 100][i] * scale
            thumbnail = CGSize(width: size, height: size)
            width = [92, 98, 102, 112][i] * scale
            spacing = [16, 16, 18, 20][i] * scale
            title = [14, 14, 15, 16][i] * scale
            detail = [12, 12, 13, 14][i] * scale
            radius = size / 2
        case .trailers:
            let i = dp >= 1200 ? 3 : dp >= 1024 ? 2 : dp >= 768 ? 1 : 0
            width = [200, 240, 260, 280][i] * scale
            thumbnail = CGSize(width: width, height: width * 9 / 16)
            spacing = [12, 12, 14, 16][i] * scale
            title = [12, 14, 15, 16][i] * scale
            detail = [10, 12, 13, 14][i] * scale
            radius = poster.desktopCornerRadius * scale
        case .posters:
            let metrics = NuvioPosterMetrics(style: poster, scale: scale)
            width = metrics.size.width
            thumbnail = metrics.size
            spacing = metrics.spacing
            title = 14 * scale
            detail = 12 * scale
            radius = metrics.radius
        }
    }

    static func initials(_ name: String) -> String {
        let parts = name.split(whereSeparator: \.isWhitespace)
        guard let first = parts.first else { return "" }
        if parts.count > 1, let last = parts.last { return (first.prefix(1) + last.prefix(1)).uppercased() }
        return first.prefix(2).uppercased()
    }

    var height: CGFloat { thumbnail.height + (kind == .trailers ? 76 : 60) * scale }
}

extension EnvironmentValues {
    @Entry var nuvioDetailRail: NuvioDetailRailMetrics? = nil
    @Entry var nuvioDetailWidth: CGFloat = 0
    @Entry var nuvioDetailGutter: CGFloat = 0
    @Entry var nuvioDetailTabbed = false
}

/// Keep the changing viewport local to the scrollbar. The rest of the shelf
/// reads only edge crossings, with no per-frame list reconstruction.
@MainActor @Observable
fileprivate final class NuvioRailPosition {
    var leading = false
    var trailing = false
    @ObservationIgnored var viewport: CGFloat = 0
    @ObservationIgnored var offset: CGFloat = 0
    @ObservationIgnored var maximum: CGFloat = 0
    private(set) var thumb: Thumb?
    struct Thumb: Equatable {
        var position: CGFloat
        var proportion: CGFloat
    }

    func update(_ value: Sample, showThumb: Bool) {
        if leading != (value.x > 1) { leading = value.x > 1 }
        if trailing != (value.x + 1 < value.maximum) { trailing = value.x + 1 < value.maximum }
        viewport = value.viewport
        maximum = value.maximum
        offset = value.x
        guard showThumb else { return }
        let next: Thumb? = maximum > 0 ? Thumb(position: offset / maximum, proportion: viewport / (maximum + viewport)) : nil
        if thumb != next { thumb = next }
    }

    struct Sample: Equatable {
        let x: CGFloat
        let viewport: CGFloat
        let maximum: CGFloat
        init(_ geo: ScrollGeometry) {
            viewport = geo.containerSize.width
            maximum = max(0, geo.contentSize.width + geo.contentInsets.leading + geo.contentInsets.trailing - viewport)
            x = min(maximum, max(0, geo.contentOffset.x + geo.contentInsets.leading))
        }
    }
}

/// A drag over the cards goes through the same local gesture recognizer as
/// the catalog shelves. Only the episode shelf exposes the desktop thumb.
struct NuvioDetailRail<Cards: View>: View {
    let scale: CGFloat
    let spacing: CGFloat
    let height: CGFloat
    var scrollbar = false
    var episodeScroll: DetailScrollMemory? = nil
    @Environment(\.detailRestoring) private var restoring
    @ViewBuilder let cards: () -> Cards
    @State private var state = NuvioRailPosition()
    @State private var pan: NuvioShelfPan?
    @State private var position = ScrollPosition()
    @State private var hovered = false
    @Environment(\.nuvioDetailGutter) private var gutter
    @Environment(\.screenIsActive) private var active
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        VStack(spacing: 8 * scale) {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: spacing) { cards() }
                    .background {
                        if let pan {
                            NuvioShelfPanAnchor(pan: pan, scale: scale, reduced: reduced)
                                .frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    .padding(.vertical, 10 * scale)
            }
            .contentMargins(.horizontal, gutter, for: .scrollContent)
            .padding(.horizontal, -gutter)
            .modifier(DetailSourceScroll(memory: episodeScroll, active: !restoring,
                                         axis: .horizontal, sharedPosition: $position))
            .frame(height: height + 20 * scale)
            .onScrollGeometryChange(for: NuvioRailPosition.Sample?.self) { geometry in
                active ? NuvioRailPosition.Sample(geometry) : nil
            } action: { _, value in
                if let value { state.update(value, showThumb: scrollbar) }
            }
            .onChange(of: active, initial: true) { _, visible in
                if visible && pan == nil { pan = NuvioShelfPan(scale: scale) }
                else if !visible, let pan {
                    pan.install(nil)
                    self.pan = nil
                }
            }
            .padding(.vertical, -10 * scale)
            .overlay(alignment: .leading) {
                if hovered && state.leading { NuvioShelfArrow(next: false, scale: scale) { page(-1) } }
            }
            .overlay(alignment: .trailing) {
                if hovered && state.trailing { NuvioShelfArrow(next: true, scale: scale) { page(1) } }
            }
            .onHomeHover { if hovered != $0 { hovered = $0 } }
            if scrollbar { NuvioRailThumb(state: state, scale: scale, position: $position) }
        }
    }

    private func page(_ direction: Int) {
        guard active else { return }
        if pan?.page(direction, leading: 0, trailing: 0) == true { return }
        let delta = NuvioShelfDrag.page(width: state.viewport, leading: 0, trailing: 0, direction: direction)
        let destination = max(0, min(state.maximum, state.offset + delta))
        withAnimation(NuvioDesktop.tween(240, reduced: reduced)) { position.scrollTo(x: destination) }
    }
}

private struct NuvioRailThumb: View {
    let state: NuvioRailPosition
    let scale: CGFloat
    @Binding var position: ScrollPosition
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.layoutDirection) private var direction
    @State private var hovered = false
    @State private var start: CGFloat?

    var body: some View {
        if let thumb = state.thumb {
            GeometryReader { geometry in
                let width = geometry.size.width
                let length = min(width, max(48 * scale, width * thumb.proportion))
                let slide = max(1, width - length)
                let active = hovered || start != nil
                let sign: CGFloat = direction == .rightToLeft ? -1 : 1
                Capsule()
                    .fill(active ? Theme.accent.opacity(0.78) : Theme.ink3.opacity(0.34))
                    .frame(width: length, height: 6 * scale)
                    .contentShape(Capsule())
                    .onHover { if hovered != $0 { hovered = $0 } }
                    .animation(NuvioDesktop.tween(180, reduced: reduced), value: active)
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .global)
                            .onChanged { drag in
                                if start == nil { start = thumb.position }
                                let relative = (start ?? 0) + drag.translation.width * sign / slide
                                position.scrollTo(x: state.maximum * min(1, max(0, relative)))
                            }
                            .onEnded { _ in start = nil }
                    )
                    .offset(x: thumb.position * slide * sign)
                    .accessibilityLabel("Episodes")
                    .accessibilityAdjustableAction { direction in
                        let x = direction == .increment ? state.offset + state.viewport : state.offset - state.viewport
                        position.scrollTo(x: min(state.maximum, max(0, x)))
                    }
            }
            .frame(height: 6 * scale)
        }
    }
}

struct NuvioSectionGroup<Content: View>: View {
    let group: MetaScreenSettings.Group
    let preferred: MetaSectionKey?
    let scale: CGFloat
    @ViewBuilder let section: (MetaSectionKey) -> Content
    @State private var selected: MetaSectionKey?
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        if let first = group.sections.first {
            let current = (selected ?? preferred).flatMap { group.sections.contains($0) ? $0 : nil } ?? first
            let tabbed = group.sections.count > 1
            // A second tab can arrive after episodes are already in view.
            // Keep the content at the same structural position in both cases.
            VStack(alignment: .leading, spacing: 16 * scale) {
                if tabbed {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 16 * scale) {
                            ForEach(group.sections) { key in
                                Button {
                                    guard key != current else { return }
                                    withAnimation(NuvioDesktop.tween(180, reduced: reduced)) { selected = key }
                                } label: {
                                    Text(NuvioText.string(key.title)).font(NuvioDesktop.font(18 * scale, .semibold))
                                        .foregroundStyle(key == current ? Theme.ink : Theme.ink3)
                                        .padding(.vertical, 8 * scale)
                                        .overlay(alignment: .bottom) {
                                            if key == current { Capsule().fill(Theme.accentFill).frame(height: 3 * scale) }
                                        }
                                }
                                .buttonStyle(.plain).accessibilityAddTraits(key == current ? .isSelected : [])
                            }
                        }
                    }
                }
                section(current).environment(\.nuvioDetailTabbed, tabbed)
            }
            .onChange(of: current, initial: true) { _, section in
                if selected == nil, preferred == nil, section == .episodes { selected = section }
            }
        }
    }
}
