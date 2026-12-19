import SwiftUI

/// An empty state's picture: three blank mockups of what will fill the space,
/// dropped into a loose pile. The back two lean and dim, the front sits nearly
/// upright. They settle in one after another when the screen opens and fan a
/// little wider under the pointer; otherwise they stay still.
/// After the mock stacks in keshav-exe/clove (MIT), reworked for Fastio.
struct GhostPile: View {
    enum Kind { case posters, wide, files }

    var kind: Kind = .posters

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var settled = false
    @State private var hovered = false

    private struct Pose { let x: CGFloat; let y: CGFloat; let turn: Double; let scale: CGFloat; let dim: Double }
    private var poses: [Pose] {
        let spread: CGFloat = hovered ? 1.18 : 1
        return [Pose(x: -46 * spread, y: -18, turn: hovered ? -10 : -7, scale: 0.92, dim: 0.5),
                Pose(x: 48 * spread, y: -8, turn: hovered ? 9 : 6, scale: 0.94, dim: 0.65),
                Pose(x: 0, y: hovered ? 8 : 12, turn: -2, scale: 1, dim: 1)]
    }

    var body: some View {
        ZStack {
            ForEach(0..<3, id: \.self) { index in
                let pose = poses[index]
                card
                    .opacity(pose.dim)
                    .scaleEffect(pose.scale)
                    .rotationEffect(.degrees(settled ? pose.turn : 0))
                    .offset(x: settled ? pose.x : 0, y: settled ? pose.y : 30)
                    .opacity(settled ? 1 : 0)
                    .animation(reduceMotion ? .easeOut(duration: 0.12)
                               : .spring(duration: 0.6, bounce: 0.22).delay(Double(index) * 0.08),
                               value: settled)
                    .animation(.spring(duration: 0.45, bounce: 0.25), value: hovered)
            }
        }
        .frame(height: kind == .posters ? 190 : 150)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onHover { hovered = $0 && !reduceMotion }
        .onAppear { settled = true }
        .accessibilityHidden(true)
    }

    @ViewBuilder private var card: some View {
        switch kind {
        case .posters: poster
        case .wide: wide
        case .files: file
        }
    }

    private func line(_ width: CGFloat, _ opacity: Double = 0.12) -> some View {
        Capsule().fill(Theme.ink.opacity(opacity)).frame(width: width, height: 6)
    }

    private func surface<S: Shape>(_ shape: S) -> some View {
        shape.fill(Theme.raised)
            .overlay(shape.stroke(.white.opacity(0.08), lineWidth: 1))
            .shadow(color: .black.opacity(0.3), radius: 10, y: 6)
    }

    private var poster: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.artwork, style: .continuous)
        return surface(shape)
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 6) { line(58, 0.16); line(36) }.padding(12)
            }
            .frame(width: 104, height: 156)
    }

    private var wide: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.artwork, style: .continuous)
        return surface(shape)
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 8) {
                    line(84, 0.16)
                    Capsule().fill(Theme.ink.opacity(0.1)).frame(height: 3)
                        .overlay(alignment: .leading) { Capsule().fill(Theme.lamp.opacity(0.7)).frame(width: 64, height: 3) }
                }
                .padding(12)
            }
            .frame(width: 180, height: 102)
    }

    private var file: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return surface(shape)
            .overlay {
                HStack(spacing: 10) {
                    RoundedRectangle(cornerRadius: 6).fill(Theme.ink.opacity(0.1)).frame(width: 30, height: 42)
                    VStack(alignment: .leading, spacing: 7) {
                        line(96, 0.16)
                        Capsule().fill(Theme.ink.opacity(0.1)).frame(width: 110, height: 3)
                            .overlay(alignment: .leading) { Capsule().fill(Theme.ok.opacity(0.8)).frame(width: 70, height: 3) }
                    }
                }
            }
            .frame(width: 190, height: 66)
    }
}
