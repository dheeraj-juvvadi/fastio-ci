import SwiftUI

struct FastioMark: View {
    var size: CGFloat = 30

    var body: some View {
        Canvas { context, canvasSize in
            let extent = 17.32 * 1.06
            let minimumY = -4.6 - (extent - 14.6) / 2
            let scale = min(canvasSize.width, canvasSize.height) / CGFloat(extent)
            let leftFace = polygon(
                [(0, 10, 0), (10, 10, 0), (10, 10, 4.6), (0, 10, 4.6)],
                scale: scale, minimumY: minimumY, extent: extent
            )
            let rightFace = polygon(
                [(10, 0, 0), (10, 10, 0), (10, 10, 4.6), (10, 0, 4.6)],
                scale: scale, minimumY: minimumY, extent: extent
            )
            let opening = polygon(
                [(2.6, 2.6, 4.6), (7.4, 2.6, 4.6), (7.4, 7.4, 4.6), (2.6, 7.4, 4.6)],
                scale: scale, minimumY: minimumY, extent: extent
            )
            var topFace = polygon(
                [(0, 0, 4.6), (10, 0, 4.6), (10, 10, 4.6), (0, 10, 4.6)],
                scale: scale, minimumY: minimumY, extent: extent
            )
            topFace.addPath(opening)
            context.fill(leftFace, with: .color(Theme.ink2))
            context.fill(rightFace, with: .color(Theme.ink3))
            context.fill(topFace, with: .color(Theme.ink), style: FillStyle(eoFill: true))
            var lampContext = context
            lampContext.clip(to: opening)
            lampContext.fill(opening, with: .color(Theme.lamp))
            lampContext.fill(
                polygon([(2.6, 2.6, 4.6), (2.6, 7.4, 4.6), (2.6, 7.4, 0), (2.6, 2.6, 0)],
                        scale: scale, minimumY: minimumY, extent: extent),
                with: .color(Color(hex: "B8341E"))
            )
            lampContext.fill(
                polygon([(2.6, 2.6, 4.6), (7.4, 2.6, 4.6), (7.4, 2.6, 0), (2.6, 2.6, 0)],
                        scale: scale, minimumY: minimumY, extent: extent),
                with: .color(Color(hex: "E8452B"))
            )
        }
        .frame(width: size, height: size)
        .accessibilityLabel("fastio")
        .accessibilityAddTraits(.isImage)
    }

    private func polygon(
        _ vertices: [(Double, Double, Double)], scale: CGFloat,
        minimumY: Double, extent: Double
    ) -> Path {
        Path { path in
            for (index, vertex) in vertices.enumerated() {
                let point = CGPoint(
                    x: CGFloat((vertex.0 - vertex.1) * 0.8660254 + extent / 2) * scale,
                    y: CGFloat((vertex.0 + vertex.1) * 0.5 - vertex.2 - minimumY) * scale
                )
                if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            path.closeSubpath()
        }
    }
}
