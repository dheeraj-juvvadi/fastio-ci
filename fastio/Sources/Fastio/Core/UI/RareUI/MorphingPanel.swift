import SwiftUI

// SwiftUI port of Rare UI's family-drawer (https://rareui.com).
// Copyright (c) 2026 Swami Malode. Licence notice: RareUINotice.swift.

/// A panel that morphs between views. Its height follows the content, and
/// when `key` changes the old view fades out at 96% scale while the new one
/// fades in. Small changes are quick and big ones take a little longer
/// (|Δheight| / 500 s, kept within 0.15–0.27 s), so the morph always reads
/// as one motion.
struct MorphingPanel<Key: Hashable, Content: View>: View {
    let key: Key
    @ViewBuilder var content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var height: CGFloat?
    @State private var shownKey: Key?
    @State private var measured: [Key: CGFloat] = [:]
    @State private var pace: Double = MorphingPanelTiming.minimum

    var body: some View {
        ZStack(alignment: .top) {
            content()
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [key] next in
                    // Views on their way in or out keep reporting; only the
                    // current one sizes the panel, the rest wait in `measured`.
                    measured[key] = next
                    if shownKey == nil || shownKey == key { resize(to: next) }
                }
                .id(key)
                .transition(.asymmetric(
                    insertion: .opacity.combined(with: .scale(scale: 0.96, anchor: .top)),
                    removal: .opacity.combined(with: .scale(scale: 0.96, anchor: .top))
                ))
        }
        .frame(height: height, alignment: .top)
        .frame(maxWidth: .infinity, alignment: .top)
        .clipped()
        .animation(curve, value: key)
        .onChange(of: key) { _, next in
            shownKey = next
            measured = measured.filter { $0.key == next }
            if let ready = measured[next] { resize(to: ready) }
        }
        .onAppear { shownKey = key }
    }

    private var curve: Animation? {
        reduceMotion ? nil : .timingCurve(0.26, 0.08, 0.25, 1, duration: pace)
    }

    private func resize(to next: CGFloat) {
        guard let current = height else {
            height = next          // first layout: no morph
            return
        }
        guard abs(current - next) > 0.5 else { return }
        pace = MorphingPanelTiming.duration(for: abs(current - next))
        withAnimation(curve) { height = next }
    }
}

enum MorphingPanelTiming {
    static let minimum = 0.15
    static let maximum = 0.27

    static func duration(for delta: CGFloat) -> Double {
        min(max(Double(delta) / 500, minimum), maximum)
    }
}
