import AVKit
import SwiftUI

/// Use AppKit's concrete player view. On macOS 27.2.1 the SwiftUI VideoPlayer
/// overlay aborts while resolving its AVPlayerView superclass on first mount.
struct NativeAVPlayerSurface: NSViewRepresentable {
    let player: AVPlayer
    let label: String

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.videoGravity = .resizeAspect
        view.showsFullScreenToggleButton = true
        view.setAccessibilityLabel(label)
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
        view.setAccessibilityLabel(label)
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        // The page owns playback. Unmounting a stale view must not pause a
        // player its owner has already attached to a replacement view.
        view.player = nil
    }
}
