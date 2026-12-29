import SwiftUI

// SwiftUI port of Rare UI's otp-input (https://rareui.com).
// Copyright (c) 2026 Swami Malode. Licence notice: RareUINotice.swift.

/// The secure field owns input. Keep the visible dots derived from its
/// length so rapid edits cannot leave an older, queued digit on screen.
struct PinSlots: View {
    /// Digits entered so far.
    let count: Int
    var length = 4
    var focused = true
    /// Bump on every rejected PIN.
    var failures = 0
    var box: CGFloat = 48

    @Environment(\.motionPolicy) private var motion
    @State private var showsError = false

    private var gap: CGFloat { (box * 0.21).rounded() }
    private var radius: CGFloat { (box * 0.25).rounded() }

    var body: some View {
        Group {
            if motion.allowsMotion {
                slots.keyframeAnimator(initialValue: CGFloat(0), trigger: failures) { row, x in
                    row.offset(x: x)
                } keyframes: { _ in
                    KeyframeTrack {
                        CubicKeyframe(-5, duration: 0.06)
                        CubicKeyframe(4, duration: 0.08)
                        CubicKeyframe(-2, duration: 0.08)
                        CubicKeyframe(0, duration: 0.10)
                    }
                }
            } else { slots }
        }
        .onChange(of: count) { _, new in
            if new > 0 && showsError { showsError = false }
        }
        .onChange(of: failures) { _, _ in showsError = true }
        .accessibilityHidden(true)
    }

    private var slots: some View {
        HStack(spacing: gap) {
            ForEach(0..<max(0, length), id: \.self) { index in slot(index) }
        }
        .overlay(alignment: .leading) {
            if focused && count >= 0 && count < length {
                caret.offset(x: CGFloat(count) * (box + gap) + box / 2 - 1)
            }
        }
        .animation(nil, value: count)
    }

    private func slot(_ index: Int) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return ZStack {
            shape.fill(motion.opaqueSurfaces ? Theme.raised : Theme.fill2)
            if showsError || motion.increaseContrast {
                shape.strokeBorder(showsError ? Theme.warn : Theme.ink, lineWidth: 2)
            }
            if index < count {
                Circle().fill(Theme.ink).frame(width: box * 0.22, height: box * 0.22)
                    .transition(.identity)
            }
        }
        .frame(width: box, height: box)
    }

    @ViewBuilder private var caret: some View {
        let bar = Capsule().fill(motion.increaseContrast ? Theme.ink : Theme.lamp)
            .frame(width: 2, height: box * 0.42)
        if motion.allowsMotion {
            bar.phaseAnimator([1.0, 1.0, 0.0, 0.0]) { bar, opacity in
                bar.opacity(opacity)
            } animation: { _ in .easeInOut(duration: 0.275) }
        } else { bar }
    }
}
