import SwiftUI

private struct FFocusRingModifier<Surface: Shape>: ViewModifier {
    let shape: Surface
    let isFocused: Bool

    func body(content: Content) -> some View {
        content.overlay {
            if isFocused {
                shape.stroke(Theme.ink, lineWidth: 2)
                    .padding(-3)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct PosterHoverModifier: ViewModifier {
    let explicitFocus: Bool
    @Environment(\.isFocused) private var focused
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .artLift(RoundedRectangle(cornerRadius: Radius.artwork, style: .continuous),
                     hovering: hovered, focused: focused || explicitFocus)
            .onHover { hovered = $0 }
            .focusEffectDisabled()
    }
}

extension View {
    func fFocusRing<Surface: Shape>(_ shape: Surface, isFocused: Bool) -> some View {
        modifier(FFocusRingModifier(shape: shape, isFocused: isFocused))
    }

    func posterHover(isFocused: Bool = false) -> some View {
        modifier(PosterHoverModifier(explicitFocus: isFocused))
    }
}
