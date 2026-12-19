import SwiftUI

/// Artwork that leans toward the pointer like a card held in the hand: up to
/// 7° of tilt, a soft glare that follows the pointer across the surface, and
/// a springy settle back to flat when the pointer leaves. Inspired by the
/// 3D-tilt study on transitions.dev; this is Fastio's own take.
private struct PosterTiltModifier<Surface: Shape>: ViewModifier {
    let shape: Surface
    var maxDegrees: Double = 7

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled
    @State private var size: CGSize = .zero
    /// Pointer position as a fraction of the card, -1…1 on each axis; nil when outside.
    @State private var pointer: CGPoint?

    private var lean: CGPoint { pointer ?? .zero }

    func body(content: Content) -> some View {
        if reduceMotion || !enabled {
            content
        } else {
            content
                .overlay { glare.allowsHitTesting(false) }
                .rotation3DEffect(.degrees(-lean.y * maxDegrees), axis: (x: 1, y: 0, z: 0), perspective: 0.6)
                .rotation3DEffect(.degrees(lean.x * maxDegrees), axis: (x: 0, y: 1, z: 0), perspective: 0.6)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
                .onContinuousHover(coordinateSpace: .local) { phase in
                    switch phase {
                    case .active(let at):
                        guard size.width > 0, size.height > 0 else { return }
                        let next = CGPoint(x: (at.x / size.width) * 2 - 1, y: (at.y / size.height) * 2 - 1)
                        // Entering eases in; following the pointer stays snappy.
                        withAnimation(pointer == nil ? Motion.snap
                                                     : .interactiveSpring(duration: 0.18)) {
                            pointer = CGPoint(x: min(1, max(-1, next.x)), y: min(1, max(-1, next.y)))
                        }
                    case .ended:
                        // Match the shared hover timing without visible overshoot.
                        withAnimation(Motion.snap) { pointer = nil }
                    }
                }
        }
    }

    private var glare: some View {
        GeometryReader { proxy in
            let center = UnitPoint(x: (lean.x + 1) / 2, y: (lean.y + 1) / 2)
            RadialGradient(colors: [.white.opacity(0.22), .white.opacity(0)],
                           center: center, startRadius: 0,
                           endRadius: max(proxy.size.width, proxy.size.height) * 0.8)
                .blendMode(.plusLighter)
                .opacity(pointer == nil ? 0 : 1)
        }
        .clipShape(shape)
    }
}

extension View {
    /// Tilts toward the pointer with a following glare; flat under Reduce Motion.
    func posterTilt<Surface: Shape>(_ shape: Surface, maxDegrees: Double = 7) -> some View {
        modifier(PosterTiltModifier(shape: shape, maxDegrees: maxDegrees))
    }
}
