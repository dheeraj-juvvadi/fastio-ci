import SwiftUI

enum Motion {
    static let reducedFadeLimit = 0.12
    static let releaseDuration = 0.09
    static let tap = Animation.easeOut(duration: releaseDuration)
    static let snap = Animation.easeOut(duration: 0.12)
    static let sheet = Animation.easeOut(duration: 0.20)
    static let lift = Animation.easeOut(duration: 0.13)
    static let flight = Animation.easeOut(duration: 0.28)
    static let page = Animation.easeOut(duration: 0.18)

    /// Only known opacity changes may animate under Reduce Motion. A generic
    /// animation could interpolate layout, a scroll position or a transform.
    struct Policy: Equatable, Sendable {
        var active = true
        var reduceMotion = false
        var reduceTransparency = false
        var increaseContrast = false

        var allowsMotion: Bool { active && !reduceMotion }
        var opaqueSurfaces: Bool { reduceTransparency || increaseContrast }

        func opacityDuration(_ duration: Double) -> Double {
            guard active, duration.isFinite, duration > 0 else { return 0 }
            return reduceMotion ? min(duration, Motion.reducedFadeLimit) : duration
        }

        func fade(_ duration: Double) -> Animation? {
            let seconds = opacityDuration(duration)
            return seconds > 0 ? .easeOut(duration: seconds) : nil
        }

        func movement(_ animation: Animation) -> Animation? {
            allowsMotion ? animation : nil
        }

        func apply(_ animation: Animation, to transaction: inout Transaction) {
            if transaction.isContinuous || !allowsMotion {
                transaction.animation = nil
            } else if !transaction.disablesAnimations {
                transaction.animation = animation
            }
        }

        func pressScale(_ pressed: Bool) -> CGFloat {
            pressed && allowsMotion ? 0.97 : 1
        }

        func pressOpacity(_ pressed: Bool) -> Double {
            pressed && active && reduceMotion ? 0.8 : 1
        }

        func pressAnimation(_ pressed: Bool) -> Animation? {
            pressed ? nil : fade(Motion.releaseDuration)
        }

        func artworkScale(raised: Bool, desktop: Bool) -> CGFloat {
            guard allowsMotion, raised else { return 1 }
            return desktop ? 1.045 : 1.035
        }

        func backdropOffset(rail: CGFloat, panel: CGFloat) -> CGFloat {
            -rail - (allowsMotion ? panel * 0.5 : 0)
        }
    }

    /// A single event must update the model, focus and presentation together,
    /// even inside an ancestor's implicit animation.
    static var immediate: Transaction {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        return transaction
    }

    @MainActor static func immediately(_ action: () -> Void) {
        withTransaction(immediate, action)
    }

    // Keep the nonoptional API for callers using withAnimation.
    static func animation(_ animation: Animation, reduceMotion: Bool) -> Animation {
        reduceMotion ? .linear(duration: 0) : animation
    }

    static func transition(reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity.animation(.easeOut(duration: reducedFadeLimit)) : .opacity.combined(with: .offset(y: 8))
    }
}

extension EnvironmentValues {
    var motionPolicy: Motion.Policy {
        Motion.Policy(active: screenIsActive && appearsActive && scenePhase == .active,
                      reduceMotion: accessibilityReduceMotion,
                      reduceTransparency: accessibilityReduceTransparency,
                      increaseContrast: colorSchemeContrast == .increased)
    }
}

private struct FMotionModifier<Value: Equatable>: ViewModifier {
    let animation: Animation
    let value: Value
    @Environment(\.motionPolicy) private var motion

    func body(content: Content) -> some View {
        content.transaction(value: value) { [motion, animation] transaction in
            motion.apply(animation, to: &transaction)
        }
    }
}

extension View {
    func fMotion<Value: Equatable>(_ animation: Animation, value: Value) -> some View {
        modifier(FMotionModifier(animation: animation, value: value))
    }
}
