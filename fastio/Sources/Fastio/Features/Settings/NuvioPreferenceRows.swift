// Desktop preference rows shared by Look and Playback.
import SwiftUI

/// Typed options let the row show its current value without interrogating a
/// native popup's view tree. The same data supplies descriptions and VoiceOver.
struct NuvioPreferenceChoice<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [Value]
    let label: (Value) -> String
    var detail: (Value) -> String? = { _ in nil }
    @Environment(\.settingsContentWidth) private var width
    @State private var presented = false

    var body: some View {
        SettingsNavigationRow(title: title, subtitle: label(selection), showsChevron: false) {
            presented = true
        }
        .accessibilityLabel(NuvioText.string(title))
        .accessibilityValue(NuvioText.string(label(selection)))
        .sheet(isPresented: $presented) {
            NuvioPreferenceSheet(title: title, width: width) {
                ForEach(options, id: \.self) { option in
                    NuvioPreferenceOption(title: label(option), detail: detail(option), selected: option == selection) {
                        if option != selection { selection = option }
                        presented = false
                    }
                }
            }
        }
        .onReceive(Settings.shared.$activeProfileID.dropFirst()) { _ in presented = false }
    }
}

/// Use intrinsic height for short lists and keep dismissal reachable for long
/// lists, larger fonts and wrapped translations.
struct NuvioPreferenceSheet<Content: View>: View {
    let title: String
    let width: CGFloat
    @ViewBuilder var content: () -> Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Text(NuvioText.string(title)).font(NuvioDesktop.font(20, .semibold))
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.system(size: 14, weight: .medium))
                        .frame(width: 32, height: 32).contentShape(Circle())
                }
                .keyboardShortcut(.cancelAction).buttonStyle(.plain)
                .accessibilityLabel(NuvioText.string("Close"))
            }
            ViewThatFits(in: .vertical) {
                contents.fixedSize(horizontal: false, vertical: true)
                ScrollView { contents.padding(.vertical, 3) }
                    .scrollBounceBehavior(.basedOnSize)
            }
        }
        .padding(20)
        .frame(width: min(520, max(300, width)), alignment: .leading)
        .frame(maxHeight: 560)
        .foregroundStyle(Theme.ink).background(Theme.surface)
        .tint(Theme.accent).preferredColorScheme(.dark)
        .onExitCommand { dismiss() }
    }

    private var contents: some View {
        VStack(alignment: .leading, spacing: 8, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct NuvioPreferenceOption: View {
    let title: String
    var detail: String? = nil
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        Button(action: action) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(NuvioText.string(title)).font(NuvioDesktop.font(15).weight(.medium)).foregroundStyle(Theme.ink)
                    if let detail, !detail.isEmpty {
                        Text(NuvioText.string(detail)).font(NuvioDesktop.font(14))
                            .foregroundStyle(Theme.ink2).lineSpacing(3)
                    }
                }
                .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                if selected {
                    Image(systemName: "checkmark").font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.focusRing).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12).frame(minHeight: 48)
            .background(selected ? Theme.focusBackground : Theme.raised, in: shape)
            .overlay { if hovering { shape.fill(Theme.ink.opacity(0.05)).allowsHitTesting(false) } }
            .contentShape(shape)
        }
        .buttonStyle(.plain).focusEffectDisabled().focused($focused)
        .fFocusRing(shape, isFocused: focused)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct NuvioResetSection<Content: View>: View {
    let title: String
    let reset: () -> Void
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    heading.fixedSize()
                    Spacer(minLength: 0)
                    resetButton.fixedSize()
                }
                VStack(alignment: .leading, spacing: 4) { heading; resetButton }
            }
            .padding(.horizontal, 24)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(SettingsRowHighlight(title: title))
    }

    private var heading: some View {
        Text(NuvioText.string(title).uppercased()).font(NuvioDesktop.font(12, .bold))
            .tracking(0.864).foregroundStyle(Theme.ink3).accessibilityAddTraits(.isHeader)
    }

    private var resetButton: some View {
        Button(action: reset) {
            Text(NuvioText.string("Reset to Default")).font(NuvioDesktop.font(15, .semibold))
                .foregroundStyle(Theme.accentFill).frame(minHeight: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(NuvioText.string("Reset to Default")), \(NuvioText.string(title))")
    }
}
