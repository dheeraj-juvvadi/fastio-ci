import SwiftUI

// SwiftUI port of Rare UI's otp-input (https://rareui.com).
// Copyright (c) 2026 Swami Malode. Licence notice: RareUINotice.swift.

/// The visible half of a PIN field: rounded slots that each catch a rolling
/// dot, a caret that glides to the next empty slot and blinks, and a wrong
/// PIN that shakes the row and rings it in red. A PIN shows dots, never digits.
/// Typing stays in the caller's (hidden) field; this only draws.
struct PinSlots: View {
    /// Digits entered so far.
    let count: Int
    var length = 4
    var focused = true
    /// Bump on every rejected PIN.
    var failures = 0
    var box: CGFloat = 48

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsError = false

    private var gap: CGFloat { (box * 0.21).rounded() }
    private var radius: CGFloat { (box * 0.25).rounded() }
    private var roll: Animation? { reduceMotion ? nil : .interpolatingSpring(stiffness: 500, damping: 34) }
    private var glide: Animation? { reduceMotion ? nil : .interpolatingSpring(stiffness: 500, damping: 40) }

    var body: some View {
        HStack(spacing: gap) {
            ForEach(0..<length, id: \.self) { index in slot(index) }
        }
        .overlay(alignment: .leading) { caret }
        .keyframeAnimator(initialValue: CGFloat(0), trigger: failures) { [reduceMotion] row, x in
            row.offset(x: reduceMotion ? 0 : x)
        } keyframes: { _ in
            // 0 → -5 → 4 → -2 → 0 over 0.32 s, easing out.
            KeyframeTrack {
                CubicKeyframe(-5, duration: 0.06)
                CubicKeyframe(4, duration: 0.08)
                CubicKeyframe(-2, duration: 0.08)
                CubicKeyframe(0, duration: 0.10)
            }
        }
        .onChange(of: count) { _, new in
            if new > 0, showsError {
                withAnimation(.easeOut(duration: 0.15)) { showsError = false }
            }
        }
        .onChange(of: failures) { _, _ in
            withAnimation(.easeOut(duration: 0.2).delay(0.15)) { showsError = true }
        }
        .accessibilityHidden(true)
    }

    private func slot(_ index: Int) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return ZStack {
            shape.fill(showsError ? Theme.warn.opacity(0.18) : Theme.fill2)
            PinDot(filled: index < count, cleared: count == 0, box: box, roll: roll)
        }
        .frame(width: box, height: box)
        .clipShape(shape)
    }

    /// Slides between slots on its own spring and blinks every 1.1 s while
    /// waiting; hidden once every slot is filled or the field loses focus.
    private var caret: some View {
        let index = min(count, length - 1)
        let x = CGFloat(index) * (box + gap) + box / 2 - 1
        return Capsule()
            .fill(Theme.lamp)
            .frame(width: 2, height: box * 0.42)
            .phaseAnimator([1.0, 1.0, 0.0, 0.0]) { bar, opacity in
                bar.opacity(reduceMotion ? 1 : opacity)
            } animation: { _ in .easeInOut(duration: 0.275) }
            .offset(x: x)
            .opacity(focused && count < length ? 1 : 0)
            .animation(glide, value: count)
            .animation(.easeOut(duration: 0.15), value: focused)
    }
}

/// One slot's dot. It always exists and rides an offset, so a cleared code can
/// roll down while a backspace lifts up; a new digit always rises from below.
private struct PinDot: View {
    let filled: Bool
    let cleared: Bool
    let box: CGFloat
    let roll: Animation?
    @State private var y: CGFloat = 0
    @State private var placed = false

    var body: some View {
        Circle()
            .fill(Theme.ink)
            .frame(width: box * 0.22, height: box * 0.22)
            .offset(y: y)
            .onAppear {
                guard !placed else { return }
                placed = true
                y = filled ? 0 : box * 1.1
            }
            .onChange(of: filled) { _, now in
                if now {
                    // Snap below first (a backspaced dot rests above), then
                    // rise on the next pass so the snap is drawn before the roll.
                    var snap = Transaction()
                    snap.disablesAnimations = true
                    withTransaction(snap) { y = box * 1.1 }
                    DispatchQueue.main.async { withAnimation(roll) { y = 0 } }
                } else {
                    withAnimation(roll) { y = (cleared ? 1.1 : -1.1) * box }
                }
            }
    }
}
