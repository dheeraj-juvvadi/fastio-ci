import SwiftUI

// MARK: - One hover, focus and press language for artwork
//
// Every piece of art in the app (posters, stills, portraits, trailers) answers
// the pointer and keyboard with a visible edge. Only the artwork transform
// eases. Focus is immediate and stays legible without movement or a shadow.

struct ArtLift<Surface: InsettableShape>: ViewModifier {
    let shape: Surface
    var hovering: Bool
    var focused: Bool
    var surface: CardDepthSurface?
    @Environment(\.isEnabled) private var enabled
    @Environment(\.catalogCardStyle) private var style
    @Environment(\.motionPolicy) private var motion

    @Environment(\.nuvioDesktopScale) private var desktopScale
    private var raised: Bool { enabled && (hovering || focused) }
    private var growing: Bool { desktopScale == nil ? raised : enabled && hovering }

    func body(content: Content) -> some View {
        Group {
            if let surface { content.catalogArtwork(shape, surface: surface, highlighted: raised) }
            else { content }
        }
            .overlay {
                // A lit top edge: the art catches light as it comes forward.
                if motion.increaseContrast || (raised && !motion.allowsMotion) {
                    shape.strokeBorder(raised ? Theme.ink : Theme.ink2, lineWidth: raised ? 2 : 1)
                        .allowsHitTesting(false)
                } else if desktopScale == nil && surface.map(style.depth.applies) != true {
                    shape.strokeBorder(
                        LinearGradient(colors: [.white.opacity(raised ? 0.38 : 0.10), .white.opacity(raised ? 0.08 : 0.03)],
                                       startPoint: .top, endPoint: .bottom), lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                if enabled && focused && (motion.increaseContrast || desktopScale == nil || NuvioInputState.shared.keyboard) {
                    shape.inset(by: -3.5)
                        .stroke(desktopScale == nil || motion.increaseContrast ? AnyShapeStyle(Theme.ink) : AnyShapeStyle(Theme.accentFill),
                                lineWidth: motion.increaseContrast ? 3 : 2)
                        .allowsHitTesting(false)
                        .transition(.identity)
                }
            }
            // Cast by the card's outline. Shadowing the finished card made the
            // whole picture an offscreen pass per card, on every scrolled frame.
            .background {
                if desktopScale == nil && !motion.opaqueSurfaces {
                    let lifted = raised && motion.allowsMotion
                    shape.fill(.black)
                        .shadow(color: .black.opacity(lifted ? 0.5 : 0.22), radius: lifted ? 22 : 7, y: lifted ? 14 : 4)
                        .allowsHitTesting(false)
                }
            }
            .animation(motion.movement(Motion.lift)) { card in
                card.scaleEffect(motion.artworkScale(raised: growing, desktop: desktopScale != nil))
            }
            .zIndex(raised ? 1 : 0)
    }
}

extension View {
    func artLift<S: InsettableShape>(_ shape: S, hovering: Bool, focused: Bool = false,
                                     surface: CardDepthSurface? = nil) -> some View {
        modifier(ArtLift(shape: shape, hovering: hovering, focused: focused, surface: surface))
    }

    /// The artwork card shape used by every still and poster.
    func artCard(_ radius: CGFloat = Radius.artwork, hovering: Bool, focused: Bool = false,
                 surface: CardDepthSurface? = nil) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return clipShape(shape).artLift(shape, hovering: hovering, focused: focused, surface: surface)
    }
}

/// The play mark that appears on playable art. One size, one material.
struct ArtPlayMark: View {
    var size: CGFloat = 46

    var body: some View {
        Image(systemName: "play.fill")
            .font(.system(size: size * 0.36, weight: .semibold))
            .foregroundStyle(Theme.canvas)
            .offset(x: size * 0.03)
            .frame(width: size, height: size)
            .background(Theme.ink, in: Circle())
            .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
            .accessibilityHidden(true)
    }
}
