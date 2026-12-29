// FullscreenAction.kt from Nuvio Desktop 0.1.45-beta, GPL-3.0.
// Adapted by Fastio. See Notices/NuvioDesktop.
import AppKit
import SwiftUI

struct NuvioHeroFullscreenGlyph: Shape {
    let exit: Bool

    func path(in rect: CGRect) -> Path {
        let unit = min(rect.width, rect.height) / 24
        var corners = Path()
        for dx: CGFloat in [-1, 1] {
            for dy: CGFloat in [-1, 1] {
                func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                    CGPoint(x: rect.midX + dx * x * unit, y: rect.midY + dy * y * unit)
                }
                if exit {
                    corners.move(to: point(11.25, 3))
                    corners.addLine(to: point(4.5, 3))
                    corners.addLine(to: point(4.5, 9.75))
                } else {
                    corners.move(to: point(4, 10))
                    corners.addLine(to: point(8, 10))
                    corners.addCurve(to: point(10, 8), control1: point(9.10457, 10), control2: point(10, 9.10457))
                    corners.addLine(to: point(10, 4))
                }
            }
        }
        return corners.strokedPath(StrokeStyle(lineWidth: 1.5 * unit, lineCap: .round, lineJoin: .round))
    }
}

struct NuvioHeroFullscreenAction: View {
    let scale: CGFloat
    @State private var owner = Owner()

    @MainActor @Observable fileprivate final class Owner {
        @ObservationIgnored weak var window: NSWindow?
        var fullScreen = false
    }

    var body: some View {
        let label = NuvioText.string(owner.fullScreen ? "Exit fullscreen" : "Fullscreen")
        Button { owner.window?.toggleFullScreen(nil) } label: {
            NuvioHeroFullscreenGlyph(exit: owner.fullScreen)
                .fill(Theme.ink)
                .frame(width: 24 * scale, height: 24 * scale)
                .frame(width: 48 * scale, height: 48 * scale)
                .background(Theme.raised.opacity(0.82), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(NuvioNavigationFeedback(radius: 24 * scale))
        .background(WindowAnchor(owner: owner))
        .accessibilityLabel(label).help(label)
        .accessibilityIdentifier("home-hero-fullscreen")
    }

    /// Restrict notifications and the action to the actual hosting window.
    /// A separate full-screen player does not change the Home icon.
    private struct WindowAnchor: NSViewRepresentable {
        let owner: Owner
        func makeNSView(context: Context) -> Anchor {
            let anchor = Anchor(frame: .zero)
            anchor.owner = owner
            return anchor
        }
        func updateNSView(_ nsView: Anchor, context: Context) {}

        final class Anchor: NSView {
            weak var owner: Owner?
            override func hitTest(_ point: NSPoint) -> NSView? { nil }
            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                let center = NotificationCenter.default
                center.removeObserver(self)
                owner?.window = window
                guard let window else { return }
                for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
                    center.addObserver(self, selector: #selector(sync), name: name, object: window)
                }
                DispatchQueue.main.async { [weak self] in self?.sync() }
            }
            @objc private func sync() {
                guard let window, let owner, owner.window === window else { return }
                owner.fullScreen = window.styleMask.contains(.fullScreen)
            }
        }
    }
}
