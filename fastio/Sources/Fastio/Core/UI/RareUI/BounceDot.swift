import SwiftUI

// SwiftUI port of Rare UI's bounce-sidebar (https://rareui.com).
// Copyright (c) 2026 Swami Malode. Licence notice: RareUINotice.swift.

/// Keep the marker at the selected centre even during rapid key repeats.
struct BounceDot: View {
    let y: CGFloat
    var size: CGFloat = 5
    var color: Color = Theme.lamp

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .offset(x: -size / 2, y: y - size / 2)
            .animation(nil, value: y)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
