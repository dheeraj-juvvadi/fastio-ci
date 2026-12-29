import AppKit
import SwiftUI

// SwiftUI port of Rare UI's CopyButton (https://rareui.com).
// Copyright (c) 2026 Swami Malode. Licence notice: RareUINotice.swift.

/// A copy action with immediate confirmation that clears after 1.5 s.
struct CopyPill: View {
    let title: String
    let text: () -> String?
    var height: CGFloat = 32

    @Environment(\.motionPolicy) private var motion
    @FocusState private var focused: Bool
    @State private var copied = false
    @State private var reset: Task<Void, Never>?

    var body: some View {
        Button(action: copy) {
            HStack(spacing: 7) {
                ZStack {
                    Image(systemName: "doc.on.doc")
                        .opacity(copied ? 0 : 1)
                    Image(systemName: "checkmark")
                        .foregroundStyle(Theme.ok)
                        .opacity(copied ? 1 : 0)
                }
                .font(.system(size: 14, weight: .medium))
                .animation(motion.fade(0.09), value: copied)
                Text(copied ? "Copied" : title)
                    .jbs(13, .semibold).lineLimit(1)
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
        .onDisappear { reset?.cancel(); copied = false }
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
