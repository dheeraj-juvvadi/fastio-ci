// SwiftUI adaptation of Nuvio Desktop 0.1.45-beta StreamsTabletLayout.kt,
// GPL-3.0. Fastio, 26 December 2026. See Notices/NuvioDesktop.
import SwiftUI

struct NuvioSourceLayout: Equatable {
    let viewport: CGSize
    let scale: CGFloat
    let compact: Bool
    let results: CGRect
    let mark: CGSize

    init(viewport: CGSize, scale: CGFloat) {
        let w = max(1, viewport.width), h = max(1, viewport.height)
        let s = max(0.5, min(2, scale))
        let narrow = w < 760 * s
        let side = min(12 * s, w / 8)
        let top = min((narrow ? 90 : 60) * s, h * 0.32)
        let bottom = min(12 * s, h * 0.08)
        let region = w / h >= 2 ? max(450 * s, h * 16 / 9 * 0.6) : w * 0.6
        let left = narrow ? side : max(w * 0.4, w - region)
        self.viewport = CGSize(width: w, height: h)
        self.scale = s
        compact = narrow
        results = CGRect(x: left, y: top, width: max(1, w - left - side), height: max(1, h - top - bottom))
        mark = CGSize(width: min(480 * s, max(1, (left - 48 * s) * 0.8)), height: min(120 * s, h * 0.4))
    }
}

/// Keep animation samples out of the results builder and its loader.
private struct SourceMarkFade: ViewModifier {
    @Environment(\.detailSourceMarkOpacity) private var opacity
    func body(content: Content) -> some View { content.opacity(opacity) }
}

/// The Details page remains mounted. Its scroll anchors, fetched catalogue,
/// and source request survive the whole trip through the picker.
struct NuvioSourceStage<Content: View>: View {
    let item: MediaItem
    let video: Video?
    let layout: NuvioSourceLayout
    @ViewBuilder let content: () -> Content
    @Environment(\.accessibilityReduceTransparency) private var flat
    @Environment(\.colorSchemeContrast) private var contrast

    private var episodeLine: String? {
        guard let video,
              let code = DetailFormatting.episodeCode(season: video.season, episode: video.episode, separator: " ")
        else { return nil }
        let title = video.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? code : "\(code) - \(title)"
    }

    var body: some View {
        let v = layout.viewport, box = layout.results, s = layout.scale
        ZStack(alignment: .topLeading) {
            if layout.compact {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.name).font(NuvioDesktop.font(19 * s, .bold)).lineLimit(1)
                    if let episodeLine { Text(episodeLine).font(NuvioDesktop.font(13 * s)).lineLimit(1) }
                }
                .foregroundStyle(.white).padding(.leading, 80 * s).padding(.trailing, 16 * s)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 48 * s)
                .padding(.top, 32 * s)
                .modifier(SourceMarkFade())
            } else {
                VStack(spacing: 12 * s) {
                    NuvioDetailMark(title: item.name, logo: item.logo, size: layout.mark,
                                    titleSize: (item.type == .movie ? 32 : 28) * s, centered: true)
                    if item.type == .series || item.type == .tv || episodeLine != nil {
                        Text(episodeLine ?? "").font(NuvioDesktop.font(16 * s, .semibold))
                            .foregroundStyle(.white.opacity(0.86)).shadow(color: .black, radius: 4)
                            .lineLimit(2).multilineTextAlignment(.center)
                            .frame(width: layout.mark.width, height: 44 * s, alignment: .top)
                    }
                }
                .frame(width: box.minX, height: v.height)
                .modifier(SourceMarkFade())
            }
            content()
                .frame(width: box.width, height: box.height, alignment: .topLeading)
                .background { glass }
                .clipShape(RoundedRectangle(cornerRadius: 24 * s, style: .circular))
                .offset(x: box.minX, y: box.minY)
                .focusSection()
        }
        .frame(width: v.width, height: v.height, alignment: .topLeading)
        .clipped().contentShape(Rectangle())
        .environment(\.flatControls, true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(NuvioText.string("Sources"))
    }

    // The title page owns the picture and shade. A single quiet surface
    // stays readable over either artwork or the profile canvas.
    private var glass: some View {
        Theme.surface.opacity(flat || contrast == .increased ? 1 : 0.9)
            .accessibilityHidden(true).allowsHitTesting(false)
    }
}
