// Nuvio Desktop 0.1.44-beta, GPL-3.0. Adapted by Fastio, 2026-12-21.
// DesktopControllerInput.kt and ControllerFocusEngine.kt. See Notices/NuvioDesktop.
import AppKit
import SwiftUI

/// GameController reports positive Y up, SDL's stick Y is positive down.
struct NuvioStickVector: Equatable, Sendable {
    let x: Float
    let y: Float
    static let zero = Self(x: 0, y: 0)

    init(x: Float, y: Float) {
        self.x = x.isFinite && abs(x) >= 0.28 ? min(1, max(-1, x)) : 0
        self.y = y.isFinite && abs(y) >= 0.28 ? min(1, max(-1, y)) : 0
    }

    static func strongest<S: Sequence>(_ vectors: S) -> Self where S.Element == Self {
        vectors.reduce(.zero) { best, next in
            Self(x: abs(next.x) > abs(best.x) ? next.x : best.x,
                 y: abs(next.y) > abs(best.y) ? next.y : best.y)
        }
    }

    var distance: CGPoint {
        if y != 0 { return CGPoint(x: 0, y: CGFloat(-y) * 32) }
        return CGPoint(x: CGFloat(x) * 24, y: 0)
    }
}

/// Resolve the active vertical document at attachment. A horizontal stick
/// event targets the focused row only, never the tab behind an overlay.
struct NuvioStickAnchor: NSViewRepresentable {
    @Environment(\.nuvioOptions) private var presenter
    @Environment(\.screenIsActive) private var active
    @Environment(\.isEnabled) private var enabled
    @Environment(\.nuvioDesktopScale) private var scale

    final class Anchor: NSView {
        static weak var selected: Anchor?
        weak var presenter: NuvioOptionPresenter?
        var eligible = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            update()
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func update() {
            if eligible, window != nil { Self.selected = self }
            else if Self.selected === self { Self.selected = nil }
        }
    }

    func makeNSView(context: Context) -> Anchor { Anchor() }

    func updateNSView(_ view: Anchor, context: Context) {
        view.presenter = presenter
        view.eligible = enabled && active && scale != nil
        view.update()
    }

    static func dismantleNSView(_ view: Anchor, coordinator: ()) {
        view.eligible = false
        view.update()
    }

    static func scroll(_ vector: NuvioStickVector, in window: NSWindow) -> Bool {
        guard vector != .zero, let root = Anchor.selected, root.eligible, root.window === window,
              root.presenter?.request == nil, !root.isHiddenOrHasHiddenAncestor,
              (window.firstResponder as? NSTextView)?.isEditable != true,
              EmbeddedPlayerPresenter.shared.overlay == nil else { return false }
        let amount = vector.distance
        let scroll: NSScrollView?
        if amount.y != 0 {
            scroll = root.enclosingScrollView
        } else if let focused = NuvioOptionAnchor.Anchor.focus, focused.window === window {
            scroll = focused.enclosingScrollView
        } else {
            scroll = (window.firstResponder as? NSView)?.enclosingScrollView
        }
        guard let scroll, scroll.window === window, !scroll.isHiddenOrHasHiddenAncestor else { return false }
        let clip = scroll.contentView
        let rect = clip.documentRect
        var point = clip.bounds.origin
        if amount.y != 0 {
            guard rect.height > clip.bounds.height else { return false }
            let proposed = point.y + (clip.isFlipped ? amount.y : -amount.y)
            point.y = max(rect.minY, min(rect.maxY - clip.bounds.height, proposed))
        } else {
            guard rect.width > clip.bounds.width else { return false }
            point.x = max(rect.minX, min(rect.maxX - clip.bounds.width, point.x + amount.x))
        }
        if clip.bounds.origin != point {
            clip.scroll(to: point)
            scroll.reflectScrolledClipView(clip)
        }
        return true
    }
}

extension View {
    /// Place on content inside a vertical ScrollView.
    func nuvioStickScrollTarget() -> some View {
        background {
            NuvioStickAnchor().frame(width: 0, height: 0).accessibilityHidden(true).allowsHitTesting(false)
        }
    }
}
