// Nuvio Desktop 0.1.44-beta, GPL-3.0. Adapted by Fastio, 2026-12-21.
// See fastio/Notices/NuvioDesktop. PosterCardDimensions.kt and ShelfComponents.kt.
import SwiftUI

/// Share geometry between live cells, skeletons, hit testing and scroll probes.
/// The transparent inset accommodates hover overdraw without adding shelf gaps.
struct NuvioPosterMetrics: Equatable, Sendable {
    let desktop: Bool
    let scale: CGFloat
    let size: CGSize
    let radius: CGFloat
    let labels: Bool
    let detail: Bool
    let hoverScale: CGFloat
    let spacing: CGFloat
    let top: CGFloat
    let labelHeight: CGFloat

    static let legacy = Self(style: .init(), scale: nil)

    init(style: PosterCustomization, scale raw: CGFloat?) {
        desktop = raw != nil
        let scale = raw.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 1
        self.scale = scale
        let landscape = style.shape == .landscape
        let base = style.width.isFinite ? min(196, max(72, style.width)) : 126
        let desktopWidth = (base * 1.4).rounded() * scale * (landscape ? 180 / 110 : 1)
        let width = desktop ? desktopWidth : HomeShelfGeometry.posterWidth
        let aspect: CGFloat = desktop && landscape ? 1.77 : style.shape.aspect
        size = CGSize(width: width, height: desktop ? width / aspect : (width / aspect).rounded())
        radius = style.shape == .circle ? width / 2 : (desktop ? style.desktopCornerRadius * scale : Radius.artwork)
        labels = style.artSource != .pictorium && style.labels != .never
        detail = desktop && labels && !landscape
        hoverScale = desktop ? 1.045 : 1.035
        spacing = desktop ? 10 * scale : 18
        top = desktop ? 12 * scale : 20
        labelHeight = labels ? (desktop ? (detail ? 50 : 26) * scale : 24) : 0
    }

    var step: CGFloat { size.width + spacing }
    var cellHeight: CGFloat { size.height + labelHeight }
    var laneHeight: CGFloat { cellHeight + 2 * top }
    var overlap: CGFloat { desktop ? top : 8 }
    var header: CGFloat { desktop ? 32 * scale : 32 }
    var headerGap: CGFloat { desktop ? 10 * scale : 12 }
    var rowHeight: CGFloat { laneHeight - 2 * overlap }
    var height: CGFloat { header + headerGap + rowHeight }
    func ordinal(at x: CGFloat) -> Int { Int(floor(x / step)) }

    /// Points are local to the stationary row. A gap or a clipped buffer
    /// tile is never a hover target, even with a fractional desktop scale.
    func hitIndex(at point: CGPoint, viewport: CGRect, padding: CGFloat, count: Int) -> Int? {
        guard point.x >= 0, point.x < viewport.width, point.y >= top, point.y < top + cellHeight,
              step.isFinite, step > 0, count > 0 else { return nil }
        let x = point.x + viewport.minX - padding
        guard x >= 0, x < CGFloat(count) * step else { return nil }
        let index = ordinal(at: x)
        return index < count && x - CGFloat(index) * step < size.width ? index : nil
    }

    /// Count the partial poster on the trailing edge. Ordinary desktop
    /// windows keep the 18-card preview, even when fewer fit at once.
    func previewLimit(width: CGFloat, padding: CGFloat) -> Int {
        guard desktop, width.isFinite, padding.isFinite, step.isFinite, step > 0 else { return 18 }
        let count = ceil((max(0, width - 2 * padding) + spacing) / step)
        return max(18, Int(exactly: count) ?? 18)
    }
}

/// The compact rounded Material chevron has a 24-unit viewport. The
/// visible stroke occupies only its middle third, including the caps.
struct NuvioShelfChevron: Shape {
    func path(in rect: CGRect) -> Path {
        let unit = min(rect.width, rect.height) / 24
        var path = Path()
        path.move(to: CGPoint(x: rect.midX - 2 * unit, y: rect.midY - 4.5 * unit))
        path.addLine(to: CGPoint(x: rect.midX + 2.5 * unit, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.midX - 2 * unit, y: rect.midY + 4.5 * unit))
        return path.strokedPath(StrokeStyle(lineWidth: 2 * unit, lineCap: .round, lineJoin: .round))
    }
}

struct NuvioShelfHeader: View {
    let title: String
    let scale: CGFloat
    let onSeeAll: (() -> Void)?
    var onTitleClick: (() -> Void)? = nil
    var onShuffle: (() -> Void)? = nil
    var compact = true
    private var side: CGFloat { (compact ? 32 : 40) * scale }

    private var label: some View {
        Text(title).font(NuvioDesktop.font(18 * scale, .semibold))
            .lineLimit(1).foregroundStyle(Theme.ink)
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }

    var body: some View {
        HStack(spacing: 8 * scale) {
            if let action = onTitleClick ?? onSeeAll {
                Button(action: action) { label }.buttonStyle(.plain)
                    .accessibilityHint(NuvioText.string("View all"))
            } else {
                label
            }
            if let onSeeAll {
                Button(action: onSeeAll) {
                    NuvioShelfChevron()
                        .fill(Theme.ink3)
                        .frame(width: (compact ? 16 : 20) * scale, height: (compact ? 16 : 20) * scale)
                        .flipsForRightToLeftLayoutDirection(true)
                        .frame(width: side, height: side)
                        .background(Theme.surface, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(NuvioText.string("View all"))
            } else {
                Color.clear.frame(width: side, height: side).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .frame(height: side)
        .contextMenu {
            if let onShuffle { Button("Play a random title", systemImage: "shuffle", action: onShuffle) }
        }
    }
}
