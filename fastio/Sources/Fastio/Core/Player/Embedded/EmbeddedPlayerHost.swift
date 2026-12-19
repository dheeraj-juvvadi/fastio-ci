import AppKit
import SwiftUI

/// Holds the player overlay while a session is on screen. The app's root view
/// shows it through `EmbeddedPlayerHost`.
@MainActor
final class EmbeddedPlayerPresenter: ObservableObject {
    static let shared = EmbeddedPlayerPresenter()
    @Published var overlay: EmbeddedPlayerOverlay?
    private init() {}
}

/// Placed over the whole window content in FastioApp. A representable gets
/// its clicks and keys from AppKit directly, unlike a view slipped under
/// NSHostingView behind SwiftUI's back.
struct EmbeddedPlayerHost: View {
    @ObservedObject private var presenter = EmbeddedPlayerPresenter.shared

    var body: some View {
        if let overlay = presenter.overlay {
            Self.mounted(overlay)
                .ignoresSafeArea()
                .transition(.opacity)
        }
    }

    /// A replacement can clear and publish the next overlay in one turn.
    /// SwiftUI may never observe nil, so each distinct native renderer needs
    /// its own mount. Plain updates of the same renderer keep its input focus.
    static func mounted<Overlay: NSView>(_ overlay: Overlay) -> some View {
        EmbeddedOverlayRepresentable(view: overlay).id(ObjectIdentifier(overlay))
    }
}

private struct EmbeddedOverlayRepresentable<Overlay: NSView>: NSViewRepresentable {
    let view: Overlay

    func makeNSView(context: Context) -> Overlay { view }
    func updateNSView(_ nsView: Overlay, context: Context) {}
}
