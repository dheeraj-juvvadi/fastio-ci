import AppKit
import SwiftUI

/// Content extends beneath the main window's transparent titlebar. AppKit owns
/// titlebar presentation during a native fullscreen transition.
struct WindowChromeConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {}

    final class Anchor: NSView {
        private var scheduled = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSWindow.didExitFullScreenNotification, object: nil)
            guard let window, !(window is NSPanel) else { return }
            center.addObserver(self, selector: #selector(scheduleConfiguration),
                name: NSWindow.didExitFullScreenNotification, object: window)
            scheduleConfiguration()
        }

        @objc private func scheduleConfiguration() {
            guard !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scheduled = false
                guard let window = self.window, !(window is NSPanel),
                      !window.styleMask.contains(.fullScreen) else { return }
                self.configure(window)
            }
        }

        private func configure(_ window: NSWindow) {
            // Writing the whole style mask can rebuild framed-window chrome.
            // Do that only when the full-size content bit really disappeared.
            if !window.styleMask.contains(.fullSizeContentView) { window.styleMask.insert(.fullSizeContentView) }
            if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
            if window.titleVisibility != .hidden { window.titleVisibility = .hidden }
            if window.toolbar?.isVisible == true { window.toolbar?.isVisible = false }
            if window.titlebarSeparatorStyle != .none { window.titlebarSeparatorStyle = .none }
            let minimum = NSSize(width: 1024, height: 680)
            if window.contentMinSize != minimum { window.contentMinSize = minimum }
            if window.hasShadow { window.hasShadow = false }
            if window.isMovableByWindowBackground { window.isMovableByWindowBackground = false }
            let canvas = NSColor(Theme.canvas)
            if window.backgroundColor != canvas { window.backgroundColor = canvas }
            if !window.isOpaque { window.isOpaque = true }
        }
    }
}
