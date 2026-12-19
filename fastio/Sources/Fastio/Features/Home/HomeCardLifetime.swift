import SwiftUI

/// Replace only the expensive descendants of a shelf or grid. The native
/// scroll view, its current offset, the loader and the focus bindings stay
/// mounted. Keeping this measurement outside Observation also avoids a
/// second layout pass after scrolling or resizing.
@MainActor
final class HomeCardExtent {
    private(set) var size: CGSize?

    func record(_ size: CGSize) {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return }
        self.size = size
    }

    func replacement(mounted: Bool, focused: Bool, voiceOver: Bool,
                     surface: CustomPosterSurface, style: @autoclosure () -> PosterCustomization) -> CGSize? {
        guard !mounted, !focused, !voiceOver, let size else { return nil }
        // These providers own request state inside the view. Recreating
        // their cards can send another request, even for identical art.
        let posters = style()
        guard posters.artSource != .pictorium, !posters.usesTemplate(on: surface) else { return nil }
        return size
    }
}

struct HomeCardLifetime: ViewModifier {
    let axis: Axis
    let focused: Bool
    @Environment(\.mountsBrowseContent) private var mounted
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.customPosterSurface) private var surface
    @State private var extent = HomeCardExtent()
    @State private var retiredSize: CGSize?

    func body(content: Content) -> some View {
        Group {
            if !mounted, let size = retiredSize {
                Color.clear
                    .frame(width: axis == .horizontal ? size.width : nil, height: size.height)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            } else {
                content.onGeometryChange(for: CGSize.self) { $0.size } action: { extent.record($0) }
            }
        }
        // Decide once on departure. Changing the poster provider in Settings
        // must not reconstruct a hidden shelf and start its private requests.
        .onChange(of: mounted) { _, visible in
            let next = extent.replacement(mounted: visible, focused: focused, voiceOver: voiceOver,
                                          surface: surface, style: Settings.shared.posters)
            if retiredSize != next { retiredSize = next }
        }
    }
}
