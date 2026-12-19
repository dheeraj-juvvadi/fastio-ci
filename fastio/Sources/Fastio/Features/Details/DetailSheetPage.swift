import AppKit
import SwiftUI

/// Details opened as a sheet over another screen: a result's Play button,
/// "More like this", a person's credits, a download.
///
/// A macOS sheet takes its content's ideal size, which left the page as a
/// narrow portrait card in a wide window. This sizes it to nearly the whole
/// window, so the hero and rows lay out as they do in the main column.
///
/// Sheets also sit above everything in the window, the embedded player
/// included, so the page closes itself as soon as the player takes over.
/// Playback runs in PlayerBridge, not in the page, so closing it is safe.
struct DetailSheetPage<Content: View>: View {
    @ViewBuilder var content: () -> Content

    @ObservedObject private var presenter = EmbeddedPlayerPresenter.shared
    @Environment(\.dismiss) private var dismiss
    @State private var size = Self.windowSize()

    var body: some View {
        content()
            .frame(width: size.width, height: size.height)
            .environment(\.railWidth, 0)
            .environment(\.pushTitle, nil)
            .onChange(of: presenter.overlay != nil) { _, playing in
                if playing { dismiss() }
            }
    }

    /// The main window's content area less a margin, so the window edge still
    /// shows around the sheet. The main window stays main while a sheet is up,
    /// so nested details size from it too rather than shrinking each level.
    @MainActor
    private static func windowSize() -> CGSize {
        let window = NSApp.mainWindow ?? NSApp.keyWindow
        let area = window?.contentLayoutRect.size ?? CGSize(width: 1280, height: 820)
        return CGSize(width: max(880, area.width - 64), height: max(600, area.height - 40))
    }
}
