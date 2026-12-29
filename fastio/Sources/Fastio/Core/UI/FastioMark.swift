import SwiftUI

/// The in-app silhouette of Ember. Leave the painted tile and sparks to macOS.
struct FastioMark: View {
    let size: CGFloat
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        EmberGlyph()
            .fill(Theme.ink.opacity(contrast == .increased ? 1 : 0.8))
            .frame(width: size, height: size)
            .allowsHitTesting(false)
            .accessibilityLabel("fastio")
            .accessibilityAddTraits(.isImage)
    }
}

/// A single outline with a wider fork for small sizes. Draw in a 100-unit square.
struct EmberGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / 100
        guard scale > 0 else { return Path() }

        var path = Path()
        path.move(to: CGPoint(x: 0, y: 91))
        path.addLine(to: CGPoint(x: 22, y: 43))
        path.addCurve(to: CGPoint(x: 77, y: 9),
                      control1: CGPoint(x: 32, y: 21), control2: CGPoint(x: 55, y: 9))
        path.addQuadCurve(to: CGPoint(x: 99, y: 15), control: CGPoint(x: 91, y: 9))
        path.addQuadCurve(to: CGPoint(x: 99, y: 17), control: CGPoint(x: 100.5, y: 16))
        path.addCurve(to: CGPoint(x: 69, y: 29),
                      control1: CGPoint(x: 91, y: 26), control2: CGPoint(x: 81, y: 27))
        path.addCurve(to: CGPoint(x: 47, y: 45),
                      control1: CGPoint(x: 57, y: 31), control2: CGPoint(x: 50, y: 36))
        path.addQuadCurve(to: CGPoint(x: 49, y: 46), control: CGPoint(x: 46.5, y: 46.5))
        path.addLine(to: CGPoint(x: 87.5, y: 38))
        path.addCurve(to: CGPoint(x: 44, y: 65),
                      control1: CGPoint(x: 78, y: 57), control2: CGPoint(x: 61, y: 61))
        path.addQuadCurve(to: CGPoint(x: 35, y: 69), control: CGPoint(x: 39, y: 66))
        path.addLine(to: CGPoint(x: 14, y: 87.5))
        path.addLine(to: CGPoint(x: 21, y: 72))
        path.closeSubpath()

        let origin = CGAffineTransform(translationX: rect.midX - 50 * scale, y: rect.midY - 50 * scale)
        return path.applying(origin.scaledBy(x: scale, y: scale))
    }
}
