import AppKit
import SwiftUI

/// Let AppKit own normal editing, completion, responder-chain shortcuts and
/// selection. A guide refresh must not replace the editor's working string.
struct LiveTVFindField: NSViewRepresentable {
    enum Phase { case slot, prepare, mounted }
    @Binding var query: String
    var phase: Phase = .mounted

    func makeNSView(context: Context) -> Host { Host(frame: .zero) }
    func updateNSView(_ host: Host, context: Context) { host.update($query, phase: phase) }
    static func dismantleNSView(_ host: Host, coordinator: ()) { host.disconnect() }

    // Keep the search slot independent of the placeholder, the current
    // query and the field editor's changing intrinsic width.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Host, context: Context) -> CGSize? {
        CGSize(width: 220, height: 26)
    }

    /// Reserve the final frame first. Create the native editor off the
    /// window hierarchy, then attach it on the next layout for first paint.
    final class Host: NSView {
        private var field: Field?

        func update(_ query: Binding<String>, phase: Phase) {
            guard phase != .slot else { return }
            if field == nil { field = Field(frame: bounds) }
            guard phase == .mounted, let field else { return }
            field.connect(query)
            if field.superview == nil {
                field.frame = bounds
                field.autoresizingMask = [.width, .height]
                addSubview(field)
            }
        }

        func disconnect() {
            field?.disconnect()
            field?.removeFromSuperview()
            field = nil
        }
    }

    final class Field: NSTextField, NSTextFieldDelegate {
        private var query: Binding<String>?
        private var lastQuery: String?
        private var deferredQuery: String?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            let label = String(localized: "Find a channel")
            placeholderString = label
            setAccessibilityLabel(label)
            isEditable = true
            isSelectable = true
            usesSingleLineMode = true
            isBezeled = true
            bezelStyle = .roundedBezel
            font = .systemFont(ofSize: 13)
            delegate = self
        }

        required init?(coder: NSCoder) { return nil }

        func connect(_ binding: Binding<String>) {
            query = binding
            let next = binding.wrappedValue
            guard lastQuery != next else { return }
            let editor = lastQuery != nil && window?.firstResponder is NSTextView ? currentEditor() as? NSTextView : nil
            lastQuery = next
            if editor?.hasMarkedText() == true {
                // A source reset during composition takes effect on commit.
                deferredQuery = next
                return
            }
            deferredQuery = nil
            if (editor?.string ?? stringValue) != next { stringValue = next }
        }

        func disconnect() {
            delegate = nil
            query = nil
            deferredQuery = nil
        }

        func controlTextDidChange(_ notification: Notification) {
            let editor = currentEditor() as? NSTextView
            edited(editor?.string ?? stringValue, marked: editor?.hasMarkedText() == true)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            edited(stringValue, marked: false)
        }

        func edited(_ value: String, marked: Bool) {
            guard !marked, let query else { return }
            if let deferredQuery {
                self.deferredQuery = nil
                if deferredQuery != value { stringValue = deferredQuery }
                return
            }
            guard lastQuery != value else { return }
            lastQuery = value
            if query.wrappedValue != value { query.wrappedValue = value }
        }
    }
}
