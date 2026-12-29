import SwiftUI

/// A small celebration for a positive toggle (watched, saved): a thin ring
/// swells out of the control while eight sparks fly outward, shrink and
/// fade, all in about half a second. It fires only on the way to `true`, so
/// undoing is quiet. Nothing plays under Reduce Motion.
private struct BurstModifier: ViewModifier {
    let isOn: Bool
    var color: Color
    var reach: CGFloat

    @Environment(\.motionPolicy) private var motion
    @State private var shots = 0

    func body(content: Content) -> some View {
        content
            .background {
                if motion.allowsMotion {
                    Circle()
                        .stroke(color.opacity(0.7), lineWidth: 1.5)
                        .keyframeAnimator(initialValue: Ring(), trigger: shots) { ring, value in
                            ring.scaleEffect(value.scale).opacity(value.opacity)
                        } keyframes: { _ in
                            KeyframeTrack(\.scale) {
                                CubicKeyframe(0.7, duration: 0.001)
                                CubicKeyframe(1.55, duration: 0.45)
                            }
                            KeyframeTrack(\.opacity) {
                                LinearKeyframe(0.9, duration: 0.001)
                                LinearKeyframe(0, duration: 0.45)
                            }
                        }
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                if motion.allowsMotion {
                    ZStack {
                        ForEach(0..<8, id: \.self) { index in
                            Circle()
                                .fill(index.isMultiple(of: 2) ? color : Theme.ink)
                                .frame(width: 4, height: 4)
                                .keyframeAnimator(initialValue: Spark(), trigger: shots) { dot, value in
                                    let angle = Double(index) / 8 * 2 * .pi - .pi / 2
                                    let distance = reach * value.travel * (index.isMultiple(of: 2) ? 1 : 0.78)
                                    dot.scaleEffect(value.size)
                                        .offset(x: cos(angle) * distance, y: sin(angle) * distance)
                                        .opacity(value.opacity)
                                } keyframes: { _ in
                                    KeyframeTrack(\.travel) {
                                        LinearKeyframe(0.35, duration: 0.001)
                                        CubicKeyframe(1, duration: 0.5)
                                    }
                                    KeyframeTrack(\.size) {
                                        LinearKeyframe(1.2, duration: 0.001)
                                        CubicKeyframe(0.2, duration: 0.5)
                                    }
                                    KeyframeTrack(\.opacity) {
                                        LinearKeyframe(1, duration: 0.25)
                                        LinearKeyframe(0, duration: 0.26)
                                    }
                                }
                        }
                    }
                    .allowsHitTesting(false)
                }
            }
            .onChange(of: isOn) { old, now in
                if now && !old && motion.allowsMotion { shots &+= 1 }
            }
    }

    private struct Ring { var scale: CGFloat = 1; var opacity: Double = 0 }
    private struct Spark { var travel: CGFloat = 0; var size: CGFloat = 1; var opacity: Double = 0 }
}

extension View {
    /// Celebrates `isOn` turning true with a ring and a ring of sparks.
    func burst(when isOn: Bool, color: Color = Theme.lamp, reach: CGFloat = 38) -> some View {
        modifier(BurstModifier(isOn: isOn, color: color, reach: reach))
    }
}
