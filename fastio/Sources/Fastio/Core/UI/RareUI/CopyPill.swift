import AppKit
import SwiftUI

// SwiftUI port of Rare UI's CopyButton (https://rareui.com).
// Copyright (c) 2026 Swami Malode. Licence notice: RareUINotice.swift.

/// A pill that copies text and says so: the copy glyph blurs out, a check
/// blurs in a beat later, and the title reads "Copied" for 1.5 s.
struct CopyPill: View {
    let title: String
    let text: () -> String?
    var height: CGFloat = 32

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool
    @State private var copied = false
    @State private var reset: Task<Void, Never>?

    var body: some View {
        Button(action: copy) {
            HStack(spacing: 7) {
                ZStack {
                    Image(systemName: "doc.on.doc")
                        .opacity(copied ? 0 : 1)
                        .blur(radius: copied ? 3 : 0)
                        .animation(.easeIn(duration: 0.14), value: copied)
                    Image(systemName: "checkmark")
                        .foregroundStyle(Theme.ok)
                        .opacity(copied ? 1 : 0)
                        .blur(radius: copied ? 0 : 3)
                        .animation(.easeOut(duration: 0.16).delay(copied ? 0.07 : 0), value: copied)
                }
                .font(.system(size: 14, weight: .medium))
                Text(copied ? "Copied" : title)
                    .jbs(13, .semibold).lineLimit(1)
                    .contentTransition(reduceMotion ? .identity : .opacity)
                    .animation(.easeOut(duration: 0.16), value: copied)
            }
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 16)
            .frame(height: min(48, max(32, height)))
            .contentShape(Capsule())
        }
        .buttonStyle(FButtonStyle(isOn: false))
        .focused($focused)
        .focusEffectDisabled()
        .environment(\.fButtonFocused, focused)
        .accessibilityLabel(copied ? "Copied" : title)
    }

    private func copy() {
        guard let value = text() else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        copied = true
        reset?.cancel()
        reset = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}
