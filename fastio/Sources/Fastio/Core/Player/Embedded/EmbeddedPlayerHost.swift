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
            EmbeddedOverlayRepresentable(view: overlay)
                .ignoresSafeArea()
                .transition(.opacity)
        }
    }
}

private struct EmbeddedOverlayRepresentable: NSViewRepresentable {
    let view: EmbeddedPlayerOverlay

    func makeNSView(context: Context) -> EmbeddedPlayerOverlay { view }
    func updateNSView(_ nsView: EmbeddedPlayerOverlay, context: Context) {}
}
