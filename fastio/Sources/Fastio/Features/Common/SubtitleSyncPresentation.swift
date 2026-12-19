import SwiftUI

struct SubtitleSyncPresentation: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if SnapshotHarness.isActive {
            content
        } else {
            content.modifier(LiveSubtitleSyncPresentation())
        }
    }
}

private struct LiveSubtitleSyncPresentation: ViewModifier {
    @ObservedObject private var player = PlayerBridge.shared

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            if player.isRunning { SubtitleSyncControls() }
        }
    }
}
