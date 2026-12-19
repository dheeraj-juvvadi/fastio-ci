import SwiftUI

/// Fastio's busy indicator: a 3 × 3 grid of dots with a band of light that
/// sweeps corner to corner every 0.9 s, each dot swelling a touch as the band
/// passes. Quieter than a spinner and in the app's own ink. Under Reduce
/// Motion the grid breathes as one instead of sweeping.
struct FLoader: View {
    enum Size { case small, regular, large }

    var size: Size = .small
    var tint: Color = Theme.ink
    var label = "Loading"

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var dot: CGFloat {
        switch size { case .small: 3; case .regular: 4; case .large: 6 }
    }
    private var gap: CGFloat { dot * 0.85 }
    private static let period = 0.9

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
            let clock = context.date.timeIntervalSinceReferenceDate
            Grid(horizontalSpacing: gap, verticalSpacing: gap) {
                ForEach(0..<3, id: \.self) { row in
                    GridRow {
                        ForEach(0..<3, id: \.self) { column in
                            let glow = level(row: row, column: column, clock: clock)
                            Circle()
                                .fill(tint)
                                .frame(width: dot, height: dot)
                                .scaleEffect(0.8 + 0.3 * glow)
                                .opacity(0.22 + 0.78 * glow)
                        }
                    }
                }
            }
        }
        .frame(width: dot * 3 + gap * 2 + 2, height: dot * 3 + gap * 2 + 2)
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityAddTraits(.updatesFrequently)
    }

    /// 0…1 brightness for one dot. The band runs along the diagonal, so the
    /// dot at row + column = 0 lights first and the far corner last.
    private func level(row: Int, column: Int, clock: TimeInterval) -> Double {
        if reduceMotion {
            return 0.5 + 0.5 * sin(clock * .pi / 1.2)
        }
        let phase = (clock / Self.period).truncatingRemainder(dividingBy: 1)
        // Six diagonals (0…4 plus one dark beat) share the cycle.
        let distance = abs(phase * 6 - Double(row + column))
        let wrapped = min(distance, 6 - distance)
        let t = max(0, 1 - wrapped / 1.4)
        return t * t * (3 - 2 * t)
    }
}

#Preview {
    HStack(spacing: 24) {
        FLoader(size: .small)
        FLoader(size: .regular)
        FLoader(size: .large)
    }
    .padding(40)
    .background(Theme.canvas)
}
