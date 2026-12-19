import SwiftUI

// SwiftUI port of Rare UI's bounce-sidebar (https://rareui.com).
// Copyright (c) 2026 Swami Malode. Licence notice: RareUINotice.swift.

/// A small dot that hops to the selected row along a shallow arc instead of
/// sliding straight: it leans out sideways mid-flight (right going down, left
/// going up) and lands in 0.25 s. The lean is about 7 points whatever the
/// distance, so short hops feel springy and long ones stay calm.
struct BounceDot: View {
    /// Centre of the selected row, in the container's coordinates.
    let y: CGFloat
    var size: CGFloat = 5
    var color: Color = Theme.lamp

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var from: CGFloat = 0
    @State private var to: CGFloat = 0
    @State private var bend: CGFloat = 0
    /// Counts hops. It only ever grows, so each hop animates from the last
    /// whole number to the next and never needs resetting to 0.
    @State private var leg: CGFloat = 0
    @State private var placed = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .modifier(ArcFlight(from: from, to: to, bend: bend, progress: leg, leg: leg, size: size))
            .opacity(placed ? 1 : 0)
            .onAppear {
                from = y
                to = y
                withAnimation(.easeOut(duration: 0.15)) { placed = true }
            }
            .onChange(of: y) { _, next in hop(to: next) }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func hop(to next: CGFloat) {
        let delta = next - to
        guard abs(delta) > 0.5 else { return }
        // Leave from where the last hop was heading; a hop interrupted
        // mid-flight starts from its target rather than snapping back.
        from = to
        to = next
        // Rare UI bends the path by min(0.8, 14 / distance) of the distance.
        let strength = min(0.8, 14 / abs(delta))
        bend = (delta > 0 ? 1 : -1) * strength * abs(delta) / 2
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { leg += 1 }
    }
}

/// Places the dot along a quadratic arc: straight in y, leaning out in x and
/// back by the end.
private struct ArcFlight: ViewModifier, Animatable {
    var from: CGFloat
    var to: CGFloat
    var bend: CGFloat
    var progress: CGFloat
    /// The hop being flown; progress runs from leg - 1 up to it.
    let leg: CGFloat
    let size: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let t = min(1, max(0, progress - (leg - 1)))
        content.offset(
            x: bend * 4 * t * (1 - t) - size / 2,
            y: from + (to - from) * t - size / 2
        )
    }
}
