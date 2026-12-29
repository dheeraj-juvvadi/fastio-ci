import SwiftUI

/// Keep the release local to the transform and opacity. Pressing again
/// immediately replaces it without animating the label, hover or focus ring.
private struct FPressFeedback: ViewModifier {
    let pressed: Bool
    @Environment(\.motionPolicy) private var motion
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        let down = enabled && pressed
        content.animation(motion.pressAnimation(down)) { label in
            label.scaleEffect(motion.pressScale(down))
                .opacity(motion.pressOpacity(down))
        }
    }
}

struct FPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.fPressFeedback(configuration.isPressed)
    }
}

private struct FFocusRingModifier<Surface: Shape>: ViewModifier {
    let shape: Surface
    let isFocused: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content.overlay {
            let strong = contrast == .increased
            if isFocused && (strong || !Theme.isNuvio || NuvioInputState.shared.keyboard) {
                ZStack {
                    if strong { shape.stroke(Color.black, lineWidth: 5) }
                    shape.stroke(Theme.isNuvio && !strong ? AnyShapeStyle(Theme.accentFill) : AnyShapeStyle(Theme.ink),
                                 lineWidth: strong ? 3 : 2)
                }
                .padding(Theme.isNuvio ? -1 : -3)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .transition(.identity)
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
            .onHomeHover { if hovered != $0 { hovered = $0 } }
            .focusEffectDisabled()
    }
}

extension View {
    func fPressFeedback(_ pressed: Bool) -> some View {
        modifier(FPressFeedback(pressed: pressed))
    }

    func fFocusRing<Surface: Shape>(_ shape: Surface, isFocused: Bool) -> some View {
        modifier(FFocusRingModifier(shape: shape, isFocused: isFocused))
    }

    func posterHover(isFocused: Bool = false) -> some View {
        modifier(PosterHoverModifier(explicitFocus: isFocused))
    }
}
