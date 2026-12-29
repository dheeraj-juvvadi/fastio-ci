import SwiftUI

struct ArtContext: EnvironmentKey {
    static let defaultValue = false
}

struct ArtContextPreferenceKey: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = nextValue() || value
    }
}

extension EnvironmentValues {
    var artContext: Bool {
        get { self[ArtContext.self] }
        set { self[ArtContext.self] = newValue }
    }
}

private struct DarkGlassKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// Controls over video: the same dark tint as the player's dock.
    var darkGlass: Bool {
        get { self[DarkGlassKey.self] }
        set { self[DarkGlassKey.self] = newValue }
    }
}

private struct FlatControlsKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// Controls on an opaque surface. Glass has nothing to refract there, and
    /// every live glass shape costs a backdrop pass and a layer tree.
    var flatControls: Bool {
        get { self[FlatControlsKey.self] }
        set { self[FlatControlsKey.self] = newValue }
    }
}

enum FGlassStyle: Equatable {
    case clear, bright, flat
}

private struct FGlassModifier<Surface: Shape>: ViewModifier {
    let shape: Surface
    let style: FGlassStyle
    let interactive: Bool
    @Environment(\.darkGlass) private var darkGlass
    @Environment(\.flatControls) private var flatControls
    @Environment(\.motionPolicy) private var motion

    @ViewBuilder
    func body(content: Content) -> some View {
        if style == .bright {
            content.background(Theme.ink, in: shape)
        } else if style == .flat || motion.opaqueSurfaces || flatControls {
            content.background(flatColor, in: shape)
                .overlay {
                    if motion.increaseContrast {
                        shape.stroke(Theme.ink, lineWidth: 1.5)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
        } else {
            // Regular glass adapts to what is behind it; the clear variant left
            // white labels unreadable over bright artwork.
            let responds = interactive && motion.allowsMotion
            content.glassEffect(darkGlass ? .regular.tint(Theme.canvas.opacity(0.7)).interactive(responds)
                                : .regular.interactive(responds), in: shape)
        }
    }

    private var flatColor: Color {
        motion.opaqueSurfaces ? Theme.raised : .white.opacity(style == .flat ? 0.05 : 0.10)
    }
}

struct FGlassGroup<Content: View>: View {
    let spacing: CGFloat
    let content: Content

    init(spacing: CGFloat = 12, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        GlassEffectContainer(spacing: spacing) { content }
    }
}

extension View {
    func fGlass<Surface: Shape>(
        _ shape: Surface, style: FGlassStyle = .clear, interactive: Bool = false
    ) -> some View {
        modifier(FGlassModifier(shape: shape, style: style, interactive: interactive))
    }

    func artContext(_ enabled: Bool = true) -> some View {
        environment(\.artContext, enabled)
            .preference(key: ArtContextPreferenceKey.self, value: enabled)
    }
}
