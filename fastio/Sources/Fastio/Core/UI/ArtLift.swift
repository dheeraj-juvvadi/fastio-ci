import SwiftUI

// MARK: - One hover, focus and press language for artwork
//
// Every piece of art in the app (posters, stills, portraits, trailers) answers
// the pointer and the keyboard the same way: it comes forward. Hover grows the
// art a little and drops a softer, deeper shadow; keyboard focus does the same
// and adds the ink ring, so focus is never carried by motion alone. Reduce
// Motion keeps the shadow and ring and drops the movement.

struct ArtLift<Surface: InsettableShape>: ViewModifier {
    let shape: Surface
    var hovering: Bool
    var focused: Bool
    var surface: CardDepthSurface?
    @Environment(\.isEnabled) private var enabled
    @Environment(\.catalogCardStyle) private var style
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var raised: Bool { enabled && (hovering || focused) }

    func body(content: Content) -> some View {
        Group {
            if let surface { content.catalogArtwork(shape, surface: surface, highlighted: raised) }
            else { content }
        }
            .overlay {
                // A lit top edge: the art catches light as it comes forward.
                if surface.map(style.depth.applies) != true {
                    shape.strokeBorder(
                        LinearGradient(colors: [.white.opacity(raised ? 0.38 : 0.10), .white.opacity(raised ? 0.08 : 0.03)],
                                       startPoint: .top, endPoint: .bottom), lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                if enabled && focused {
                    shape.inset(by: -3.5).stroke(Theme.ink, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
            // Cast by the card's outline. Shadowing the finished card made the
            // whole picture an offscreen pass per card, on every scrolled frame.
            .background {
                shape.fill(.black)
                    .shadow(color: .black.opacity(raised ? 0.5 : 0.22), radius: raised ? 22 : 7, y: raised ? 14 : 4)
                    .allowsHitTesting(false)
            }
            .scaleEffect(raised && !reduceMotion ? 1.035 : 1)
            .fMotion(Motion.lift, value: raised)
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
