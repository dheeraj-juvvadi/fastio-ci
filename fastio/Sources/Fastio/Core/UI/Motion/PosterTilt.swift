import SwiftUI

/// Artwork that leans toward the pointer like a card held in the hand: up to
/// 7° of tilt, a soft glare that follows the pointer across the surface, and
/// a short return to flat when the pointer leaves. Inspired by the
/// 3D-tilt study on transitions.dev; this is Fastio's own take.
private struct PosterTiltModifier<Surface: Shape>: ViewModifier {
    let shape: Surface
    var maxDegrees: Double = 7
    let knownSize: CGSize?

    @Environment(\.motionPolicy) private var motion
    @Environment(\.homeScrollActivity) private var activity
    @Environment(\.isEnabled) private var enabled
    @State private var size: CGSize = .zero
    /// Pointer position as a fraction of the card, -1…1 on each axis; nil when outside.
    @State private var pointer: CGPoint?

    private var lean: CGPoint { motion.allowsMotion ? (pointer ?? .zero) : .zero }

    func body(content: Content) -> some View {
        if motion.reduceMotion || !enabled {
            content
        } else {
            measured(content)
                .overlay {
                    if pointer != nil && motion.active && !motion.opaqueSurfaces { glare.allowsHitTesting(false) }
                }
                .rotation3DEffect(.degrees(-lean.y * maxDegrees), axis: (x: 1, y: 0, z: 0), perspective: 0.6)
                .rotation3DEffect(.degrees(lean.x * maxDegrees), axis: (x: 0, y: 1, z: 0), perspective: 0.6)
                .onChange(of: pointer != nil && (!motion.active || activity?.moving == true)) { _, cancel in
                    if cancel { Motion.immediately { pointer = nil } }
                }
                .onDisappear { pointer = nil }
                .onContinuousHover(coordinateSpace: .local) { phase in
                    switch phase {
                    case .active(let at):
                        let size = knownSize ?? size
                        guard motion.allowsMotion, activity?.moving != true, size.width > 0, size.height > 0,
                              at.x.isFinite, at.y.isFinite else { return }
                        let next = CGPoint(x: (at.x / size.width) * 2 - 1, y: (at.y / size.height) * 2 - 1)
                        let clamped = CGPoint(x: min(1, max(-1, next.x)), y: min(1, max(-1, next.y)))
                        guard pointer != clamped else { return }
                        Motion.immediately { pointer = clamped }
                    case .ended:
                        if pointer != nil { withAnimation(motion.movement(Motion.tap)) { pointer = nil } }
                    }
                }
        }
    }

    @ViewBuilder private func measured(_ content: Content) -> some View {
        if knownSize == nil {
            content.onGeometryChange(for: CGSize.self) { $0.size } action: { if size != $0 { size = $0 } }
        } else {
            content
        }
    }

    private var glare: some View {
        let bounds = knownSize ?? size
        let center = UnitPoint(x: (lean.x + 1) / 2, y: (lean.y + 1) / 2)
        return RadialGradient(colors: [.white.opacity(0.22), .white.opacity(0)],
                              center: center, startRadius: 0, endRadius: max(bounds.width, bounds.height) * 0.8)
            .blendMode(.plusLighter)
            .clipShape(shape)
    }
}

extension View {
    /// Tilts toward the pointer with a following glare; flat under Reduce Motion.
    func posterTilt<Surface: Shape>(_ shape: Surface, maxDegrees: Double = 7, size: CGSize? = nil) -> some View {
        modifier(PosterTiltModifier(shape: shape, maxDegrees: maxDegrees, knownSize: size))
    }
}
