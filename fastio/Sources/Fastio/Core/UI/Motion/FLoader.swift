import SwiftUI

/// Fastio's busy indicator: a 3 × 3 grid of dots with a band of light that
/// sweeps corner to corner every 0.9 s, each dot swelling a touch as the band
/// passes. Inactive and reduced-motion surfaces use a static grid.
struct FLoader: View {
    enum Size { case small, regular, large }

    var size: Size = .small
    var tint: Color = Theme.ink
    var label = "Loading"

    @Environment(\.motionPolicy) private var motion

    private var dot: CGFloat {
        switch size { case .small: 3; case .regular: 4; case .large: 6 }
    }
    private var gap: CGFloat { dot * 0.85 }
    private static let period = 0.9

    var body: some View {
        Group {
            if motion.allowsMotion {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                    grid(at: context.date.timeIntervalSinceReferenceDate)
                }
            } else { grid(at: nil) }
        }
        .frame(width: dot * 3 + gap * 2 + 2, height: dot * 3 + gap * 2 + 2)
        .accessibilityElement()
        .accessibilityLabel(label)
    }

    private func grid(at clock: TimeInterval?) -> some View {
        Grid(horizontalSpacing: gap, verticalSpacing: gap) {
            ForEach(0..<3, id: \.self) { row in
                GridRow {
                    ForEach(0..<3, id: \.self) { column in
                        let glow = clock.map { level(row: row, column: column, clock: $0) } ?? 1
                        Circle()
                            .fill(tint)
                            .frame(width: dot, height: dot)
                            .scaleEffect(clock == nil ? 1 : 0.8 + 0.3 * glow)
                            .opacity(motion.increaseContrast ? 0.6 + 0.4 * glow : 0.22 + 0.78 * glow)
                    }
                }
            }
        }
    }

    /// 0…1 brightness for one dot. The band runs along the diagonal, so the
    /// dot at row + column = 0 lights first and the far corner last.
    private func level(row: Int, column: Int, clock: TimeInterval) -> Double {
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
