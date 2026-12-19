import SwiftUI

enum Motion {
    static let tap = Animation.easeOut(duration: 0.09)
    static let snap = Animation.spring(response: 0.22, dampingFraction: 1)
    static let sheet = Animation.spring(response: 0.32, dampingFraction: 1)
    /// Artwork coming forward under the pointer or keyboard.
    static let lift = Animation.spring(response: 0.3, dampingFraction: 0.82)
    /// Artwork travelling between a card and a page.
    static let flight = Animation.spring(response: 0.42, dampingFraction: 0.92)
    static let page = Animation.easeOut(duration: 0.18)

    static func animation(_ animation: Animation, reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: 0.12) : animation
    }

    static func transition(reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 8))
    }
}

private struct FMotionModifier<Value: Equatable>: ViewModifier {
    let animation: Animation
    let value: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(Motion.animation(animation, reduceMotion: reduceMotion), value: value)
    }
}

extension View {
    func fMotion<Value: Equatable>(_ animation: Animation, value: Value) -> some View {
        modifier(FMotionModifier(animation: animation, value: value))
    }
}
