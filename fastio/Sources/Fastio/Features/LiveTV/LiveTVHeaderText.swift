import AppKit
import SwiftUI

/// Resolve the localized heading and its first font layout off the main actor.
/// Only the text and its intrinsic size cross back to the view.
struct LiveTVPageTitle: Sendable {
    let text: String
    let size: CGSize
    static var font: NSFont { NSFont.systemFont(ofSize: 30, weight: .bold) }

    static func prepare() async -> Self {
        let text = NSLocalizedString("Live TV", comment: "Live TV page heading")
        let size = NSAttributedString(string: text, attributes: [.font: font]).size()
        return Self(text: text, size: size)
    }
}

/// The guide's static labels each occupy a single intrinsic line.
/// Share the AppKit text path used by the adjacent channel and source controls.
struct LiveTVHeaderText: NSViewRepresentable {
    enum Style { case title, metadata, instruction }
    let title: String
    let style: Style
    var measuredSize: CGSize?

    func makeNSView(context: Context) -> Line { Line(frame: .zero) }
    func updateNSView(_ line: Line, context: Context) {
        line.update(title, style: style, measuredSize: measuredSize)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Line, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }

    final class Line: NSView {
        private static let heading: [NSAttributedString.Key: Any] = [
            .font: LiveTVPageTitle.font, .foregroundColor: NSColor(Theme.ink)
        ]
        private static let summary: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), .foregroundColor: NSColor(Theme.ink2)
        ]
        private static let hint: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor(Theme.ink2)
        ]
        private var style: Style?
        private var label = NSAttributedString(string: "")
        private var size: NSSize = .zero

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            setAccessibilityElement(true)
            setAccessibilityRole(.staticText)
        }

        required init?(coder: NSCoder) { return nil }
        override var intrinsicContentSize: NSSize { size }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func update(_ text: String, style: Style, measuredSize: CGSize? = nil) {
            guard self.style != style || label.string != text else { return }
            self.style = style
            let attributes: [NSAttributedString.Key: Any] = switch style {
            case .title: Self.heading
            case .metadata: Self.summary
            case .instruction: Self.hint
            }
            label = NSAttributedString(string: text, attributes: attributes)
            setAccessibilityValue(text)
            let measured = measuredSize ?? label.size()
            let next = NSSize(width: ceil(measured.width), height: ceil(measured.height))
            if size != next {
                size = next
                if superview != nil { invalidateIntrinsicContentSize() }
            }
            needsDisplay = true
        }

        override func draw(_ dirtyRect: NSRect) { label.draw(at: .zero) }
    }
}
