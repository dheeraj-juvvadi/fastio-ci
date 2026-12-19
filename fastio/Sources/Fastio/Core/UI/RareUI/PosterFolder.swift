import SwiftUI

// SwiftUI port of Rare UI's folder-component (https://rareui.com).
// Copyright (c) 2026 Swami Malode. Licence notice: RareUINotice.swift.

/// A collection as a folder: up to three posters peek out of it, fanned a
/// little. On hover they lift and fan wider, each a beat after the one in
/// front, while the folder's front flap tips back to show them. Drawn on
/// Rare UI's 321 × 270 grid and scaled to fit.
struct PosterFolder: View {
    let posters: [URL]
    var hovered = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let base = CGSize(width: 321, height: 270)
    private static let card = CGSize(width: 164, height: 214)

    /// Rest and hover poses for the back, middle and front card.
    private struct Pose { let x: CGFloat; let y: CGFloat; let turn: Double; let delay: Double }
    private static let rest = [Pose(x: 40, y: -10, turn: 10, delay: 0),
                               Pose(x: 3, y: -20, turn: 2, delay: 0),
                               Pose(x: -40, y: -22, turn: -5, delay: 0)]
    private static let lifted = [Pose(x: 40, y: -30, turn: 14, delay: 0.12),
                                 Pose(x: 3, y: -35, turn: -1, delay: 0.06),
                                 Pose(x: -40, y: -44, turn: -9, delay: 0)]

    var body: some View {
        GeometryReader { proxy in
            let scale = min(proxy.size.width / Self.base.width, proxy.size.height / Self.base.height)
            folder
                .frame(width: Self.base.width, height: Self.base.height)
                .scaleEffect(scale)
                .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .accessibilityHidden(true)
    }

    private var folder: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 25, style: .continuous)
                .fill(Theme.raised2)
                .overlay(RoundedRectangle(cornerRadius: 25, style: .continuous)
                    .strokeBorder(.white.opacity(0.06), lineWidth: 1))
            ForEach(0..<3, id: \.self) { index in card(index) }
            flap
        }
    }

    private func card(_ index: Int) -> some View {
        let pose = (hovered ? Self.lifted : Self.rest)[index]
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        return ZStack {
            shape.fill(Theme.raised)
            // Back card takes the third poster, so the newest sits in front.
            let slot = 2 - index
            if slot < posters.count {
                CachedImage(url: posters[slot], contentMode: .fill,
                            targetSize: CGSize(width: 220, height: 290),
                            placeholder: { Color.clear }, failure: { Color.clear })
            }
        }
        .frame(width: Self.card.width, height: Self.card.height)
        .clipShape(shape)
        .overlay(shape.strokeBorder(.white.opacity(0.1), lineWidth: 1))
        .shadow(color: .black.opacity(0.35), radius: 8, y: 4)
        .rotationEffect(.degrees(pose.turn))
        .offset(x: pose.x, y: pose.y)
        .animation(reduceMotion ? nil : .interpolatingSpring(stiffness: 120, damping: 13).delay(pose.delay),
                   value: hovered)
    }

    /// The front of the folder, hinged at its bottom edge.
    private var flap: some View {
        FolderFlap()
            .fill(.ultraThinMaterial)
            .overlay(FolderFlap().fill(Theme.raised2.opacity(0.55)))
            .overlay(FolderFlap().stroke(.white.opacity(0.1), lineWidth: 1))
            .frame(width: 321, height: 241)
            // Top edge leans away from the viewer (CSS rotateX(-15deg / -45deg)).
            .rotation3DEffect(.degrees(hovered ? 45 : 15), axis: (x: 1, y: 0, z: 0),
                              anchor: .bottom, perspective: 0.4)
            .offset(y: 16)
            .shadow(color: .black.opacity(0.3), radius: 10, y: -2)
            .animation(reduceMotion ? nil : .interpolatingSpring(stiffness: 120, damping: 14), value: hovered)
    }
}

/// Rare UI's flap outline on its 321 × 241 grid: a rounded panel whose top
/// edge steps up into a tab on the left.
private struct FolderFlap: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 321, sy = rect.height / 241
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy) }
        var path = Path()
        path.move(to: p(0, 25))
        path.addCurve(to: p(25, 0), control1: p(0, 11.1929), control2: p(11.1929, 0))
        path.addLine(to: p(136.084, 0))
        path.addCurve(to: p(154.42, 8.00608), control1: p(143.044, 0), control2: p(149.689, 2.90139))
        path.addLine(to: p(178.08, 33.5343))
        path.addCurve(to: p(196.416, 41.5404), control1: p(182.811, 38.639), control2: p(189.456, 41.5404))
        path.addLine(to: p(296, 41.5404))
        path.addCurve(to: p(321, 66.5404), control1: p(309.807, 41.5404), control2: p(321, 52.7333))
        path.addLine(to: p(321, 216))
        path.addCurve(to: p(296, 241), control1: p(321, 229.807), control2: p(309.807, 241))
        path.addLine(to: p(25, 241))
        path.addCurve(to: p(0, 216), control1: p(11.1929, 241), control2: p(0, 229.807))
        path.closeSubpath()
        return path
    }
}
