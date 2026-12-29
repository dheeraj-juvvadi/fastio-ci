import AppKit
import SwiftUI

private struct SettingsInlinePageKey: EnvironmentKey {
    static let defaultValue = false
}

private struct SettingsEmbeddedPageKey: EnvironmentKey {
    static let defaultValue = false
}

private struct SettingsCanNavigateBackKey: EnvironmentKey {
    static let defaultValue = true
}

private struct SettingsRowTargetKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

private struct SettingsContentWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = 760
}

private struct SettingsControlInsetsKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var settingsCanNavigateBack: Bool {
        get { self[SettingsCanNavigateBackKey.self] }
        set { self[SettingsCanNavigateBackKey.self] = newValue }
    }

    fileprivate var settingsControlInsets: Bool {
        get { self[SettingsControlInsetsKey.self] }
        set { self[SettingsControlInsetsKey.self] = newValue }
    }
    var settingsInlinePage: Bool {
        get { self[SettingsInlinePageKey.self] }
        set { self[SettingsInlinePageKey.self] = newValue }
    }
    var settingsEmbeddedPage: Bool {
        get { self[SettingsEmbeddedPageKey.self] }
        set { self[SettingsEmbeddedPageKey.self] = newValue }
    }
    var settingsRowTarget: String? {
        get { self[SettingsRowTargetKey.self] }
        set { self[SettingsRowTargetKey.self] = newValue }
    }
    var settingsContentWidth: CGFloat {
        get { self[SettingsContentWidthKey.self] }
        set { self[SettingsContentWidthKey.self] = newValue }
    }
}

struct SettingsSection<Content: View>: View {
    let title: String
    var caption: String? = nil
    var flushHeading = false
    @ViewBuilder var content: () -> Content
    @Environment(\.settingsLedger) private var ledger
    var body: some View {
        VStack(alignment: .leading, spacing: Theme.isNuvio ? 12 : ledger == nil ? 10 : 5) {
            if !title.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) { heading }
                    VStack(alignment: .leading, spacing: 4) { heading }
                }
                .padding(.leading, Theme.isNuvio ? (flushHeading ? 0 : 24) : ledger == nil ? 4 : 0)
            }
            content()
        }
        .modifier(SettingsRowHighlight(title: title))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var heading: some View {
        Text(Theme.isNuvio ? NuvioText.string(title) : title.asTitle)
            .font(Theme.isNuvio ? NuvioDesktop.font(12, .bold) : .system(size: ledger == nil ? 16 : 15, weight: .semibold))
            .tracking(Theme.isNuvio ? 0.864 : 0)
            .foregroundStyle(Theme.isNuvio ? Theme.ink3 : Theme.ink)
            .accessibilityAddTraits(.isHeader)
        if let caption {
            Text(NuvioText.string(caption)).jbs(13).foregroundStyle(Theme.ink2)
        }
    }
}

struct SettingsGroup<Content: View>: View {
    @ViewBuilder var content: () -> Content
    @Environment(\.settingsLedger) private var ledger
    var body: some View {
        // One surface per group; a hairline separates rows so the eye runs down
        // the labels and the controls as two columns.
        VStack(alignment: .leading, spacing: 0) {
            Group(subviews: content()) { rows in
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    row.frame(maxWidth: .infinity, alignment: .leading)
                        .overlay(alignment: .top) {
                            if index > 0 || ledger != nil {
                                Rectangle().fill(Theme.isNuvio ? Theme.line : SettingsLedgerStyle.line)
                                    .frame(height: Theme.isNuvio ? 0.5 : 1)
                                    .padding(.leading, Theme.isNuvio ? 78 : ledger == nil ? 20 : 0)
                                    .allowsHitTesting(false)
                            }
                        }
                }
            }
        }
        .background(ledger == nil ? Theme.surface : .clear)
        .modifier(SettingsGroupShape(rounded: ledger == nil))
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(SettingsButtonMaterial())
        .tint(Theme.isNuvio ? Theme.accent : ledger == nil ? Theme.ink : .white)
        .toggleStyle(SettingsToggleStyle())
    }
}

private struct SettingsGroupShape: ViewModifier {
    var rounded: Bool
    func body(content: Content) -> some View {
        if rounded && Theme.isNuvio {
            content.clipShape(.rect(cornerRadius: 24))
                .overlay { RoundedRectangle(cornerRadius: 24).strokeBorder(Theme.line, lineWidth: 0.5).allowsHitTesting(false) }
        } else if rounded { content.clipShape(.rect(cornerRadius: 16)) }
        else { content }
    }
}

struct SettingsButtonMaterial: ViewModifier {
    @Environment(\.settingsLedger) private var ledger
    func body(content: Content) -> some View {
        if ledger == nil && !Theme.isNuvio { content.buttonStyle(.glass) }
        else { content.buttonStyle(.bordered) }
    }
}

struct SettingsDivider: View {
    var body: some View { EmptyView() }
}

struct SettingsChevron: View {
    var body: some View {
        Image(systemName: Theme.isNuvio ? "chevron.forward" : "chevron.right")
            .font(FFont.caption.weight(.semibold))
            .foregroundStyle(Theme.ink3)
    }
}

struct SettingsBadge: View {
    let text: String
    var body: some View { FTag(text) }
}

private struct SettingsRowLabel: View {
    let title: String
    let subtitle: String?
    var systemImage: String? = nil
    var enabled = true
    var badge: String? = nil
    @Environment(\.settingsLedger) private var ledger
    @Environment(\.settingsContentWidth) private var width
    var body: some View {
        if ledger != nil {
            HStack(spacing: 12) {
                Text(title).font(.system(size: 13, weight: .medium))
                    .frame(width: width >= 600 ? 218 : width >= 450 ? 166 : 128, alignment: .leading)
                    .lineLimit(2)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.system(size: 13))
                        .foregroundStyle(SettingsLedgerStyle.muted)
                        .lineLimit(2)
                        .help(subtitle)
                }
                if let badge { SettingsBadge(text: badge) }
                Spacer(minLength: 0)
            }
            .foregroundStyle(enabled ? SettingsLedgerStyle.ink : SettingsLedgerStyle.muted)
        } else {
            originalLabel
        }
    }

    private var originalLabel: some View {
        HStack(spacing: Theme.isNuvio ? 16 : 12) {
            if let systemImage, Theme.isNuvio {
                ServiceNavigationGlyph(name: systemImage, size: 24).accessibilityHidden(true)
                    .foregroundStyle(Theme.accent)
                    .frame(width: 42, height: 42)
                    .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
            } else if let systemImage {
                Image(systemName: systemImage).font(FFont.body)
                    .foregroundStyle(Theme.ink2)
                    .frame(width: 32, height: 32).fGlass(Circle(), style: .flat)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(NuvioText.string(title)).jbs(Theme.isNuvio ? 15 : 14, Theme.isNuvio ? .regular : .semibold)
                        .foregroundStyle(enabled ? Theme.ink : Theme.ink2)
                    if let badge { SettingsBadge(text: badge) }
                }
                if let subtitle, !subtitle.isEmpty {
                    Text(NuvioText.string(subtitle)).jbs(Theme.isNuvio ? 14 : 13)
                        .foregroundStyle(Theme.isNuvio ? Theme.ink3.opacity(0.92) : Theme.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SettingsRowLayout<Label: View, Control: View>: View {
    var isSwitch = false
    @ViewBuilder var label: () -> Label
    @ViewBuilder var control: () -> Control
    @Environment(\.settingsControlInsets) private var hasOuterInsets
    @Environment(\.settingsLedger) private var ledger
    @Environment(\.settingsContentWidth) private var width

    var body: some View {
        Group {
            if (ledger != nil || Theme.isNuvio) && width >= 450 {
                HStack(spacing: 12) {
                    label().frame(maxWidth: .infinity, alignment: .leading)
                    control().layoutPriority(1)
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 20) {
                        label().frame(minWidth: ledger == nil ? 200 : 145, maxWidth: .infinity, alignment: .leading)
                        control()
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        label()
                        control()
                    }
                }
            }
        }
        .frame(minHeight: Theme.isNuvio && isSwitch ? 48 : nil)
        .padding(.horizontal, ledger != nil || hasOuterInsets ? 0 : 20)
        .padding(.vertical, ledger != nil ? 5 : hasOuterInsets ? 0 : Theme.isNuvio ? 16 : 10)
        .frame(minHeight: ledger != nil ? 44 : hasOuterInsets ? 36 : 52)
    }
}

struct SettingsRowHighlight: ViewModifier {
    let title: String
    @Environment(\.settingsRowTarget) private var target
    @State private var flashing = false
    @State private var hovering = false
    @Environment(\.settingsLedger) private var ledger
    @Environment(\.settingsEditChapter) private var chapter

    func body(content: Content) -> some View {
        let entry = ledger == nil ? nil : SettingsLedgerFields.field(title, in: chapter)
        let changed = entry?.isChanged() == true
        HStack(spacing: 0) {
            content
            if changed, let entry, let ledger {
                Button {
                    ledger.reset([entry], label: "\(title) reset")
                } label: {
                    Image(systemName: "arrow.counterclockwise").font(.system(size: 11))
                        .frame(width: 23, height: 24)
                }
                .buttonStyle(.plain)
                .foregroundStyle(SettingsLedgerStyle.secondary)
                .help("Reset \(title) to \(entry.defaultValue)")
                .accessibilityLabel("Reset \(title) to default")
            }
        }
        .overlay(alignment: .leading) {
            if changed {
                Circle().fill(.white).frame(width: 4, height: 4).offset(x: -9)
                    .accessibilityHidden(true).allowsHitTesting(false)
            }
        }
        .onHover { hovering = $0 }
        .id(title)
            .background(flashing || (ledger != nil && hovering) ? Theme.ink.opacity(flashing ? 0.08 : 0.035) : .clear,
                        in: RoundedRectangle(cornerRadius: 12))
            .task(id: target) {
                guard target == title else { return }
                flashing = true
                try? await Task.sleep(for: .milliseconds(400))
                flashing = false
            }
            .onDisappear { flashing = false }
    }
}

struct SettingsNavigationRow<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    var systemImage: String? = nil
    var showsChevron = true
    var enabled = true
    var badge: String? = nil
    @ViewBuilder var trailing: () -> Trailing
    let action: () -> Void
    @State private var hovering = false
    @FocusState private var focused: Bool
    var body: some View {
        Button(action: action) {
            SettingsRowLayout {
                SettingsRowLabel(title: title, subtitle: subtitle, systemImage: systemImage,
                                 enabled: enabled, badge: badge)
            } control: {
                HStack(spacing: 8) {
                    trailing()
                    if showsChevron && !Theme.isNuvio { SettingsChevron() }
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain).disabled(!enabled)
        .background(hovering && enabled ? Theme.ink.opacity(0.04) : .clear,
                    in: RoundedRectangle(cornerRadius: 12))
        .onHover { hovering = $0 }.focused($focused)
        .fFocusRing(RoundedRectangle(cornerRadius: 12), isFocused: focused)
        .modifier(SettingsRowHighlight(title: title))
    }
}

extension SettingsNavigationRow where Trailing == EmptyView {
    init(title: String, subtitle: String? = nil, systemImage: String? = nil,
         showsChevron: Bool = true, enabled: Bool = true, badge: String? = nil,
         action: @escaping () -> Void) {
        self.init(title: title, subtitle: subtitle, systemImage: systemImage,
                  showsChevron: showsChevron, enabled: enabled, badge: badge,
                  trailing: { EmptyView() }, action: action)
    }
}

struct SettingsStaticRow<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    var systemImage: String? = nil
    var badge: String? = nil
    @ViewBuilder var trailing: () -> Trailing
    var body: some View {
        SettingsRowLayout {
            SettingsRowLabel(title: title, subtitle: subtitle, systemImage: systemImage, badge: badge)
        } control: { trailing() }
        .modifier(SettingsRowHighlight(title: title))
    }
}

/// The system switch, in the app's accent.
struct SettingsToggleStyle: ToggleStyle {
    var showsLabel = true
    @Environment(\.settingsLedger) private var ledger

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 16) {
            if showsLabel { configuration.label }
            if Theme.isNuvio {
                NuvioToggle(enabled: configuration.$isOn)
            } else {
                Toggle(isOn: configuration.$isOn) { configuration.label }
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(ledger == nil ? Theme.lamp : .white)
                    .controlSize(ledger == nil ? .regular : .small)
            }
        }
    }
}

struct SettingsSwitchRow: View {
    let title: String
    var subtitle: String? = nil
    let isOn: Binding<Bool>
    var enabled = true
    var badge: String? = nil
    @Environment(\.settingsLedger) private var ledger
    @Environment(\.settingsEditChapter) private var chapter
    var body: some View {
        if Theme.isNuvio {
            Button { isOn.wrappedValue.toggle() } label: {
                SettingsRowLayout(isSwitch: true) {
                    SettingsRowLabel(title: title, subtitle: subtitle, enabled: enabled, badge: badge)
                } control: {
                    NuvioSwitchFace(isOn: isOn.wrappedValue)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .accessibilityRepresentation { Toggle(title, isOn: isOn).toggleStyle(.switch) }
            .modifier(SettingsRowHighlight(title: title))
        } else {
            SettingsRowLayout {
                SettingsRowLabel(title: title, subtitle: subtitle, enabled: enabled, badge: badge)
            } control: {
                Toggle(title, isOn: ledgerBinding(isOn, title, chapter, ledger)).labelsHidden().toggleStyle(SettingsToggleStyle(showsLabel: false))
                    .disabled(!enabled).fixedSize().accessibilityLabel(title)
            }
            .modifier(SettingsRowHighlight(title: title))
        }
    }
}

struct SettingsSliderRow: View {
    let title: String
    var subtitle: String? = nil
    let value: Binding<Double>
    let range: ClosedRange<Double>
    var step: Double = 1
    var enabled = true
    var badge: String? = nil
    let valueText: (Double) -> String
    @Environment(\.settingsLedger) private var ledger
    @Environment(\.settingsEditChapter) private var chapter
    @Environment(\.settingsControlInsets) private var outerInsets
    @ViewBuilder var body: some View {
        if Theme.isNuvio && ledger == nil {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    SettingsRowLabel(title: title, subtitle: subtitle, enabled: enabled, badge: badge)
                    Text(valueText(value.wrappedValue))
                        .font(NuvioDesktop.font(15, .semibold)).monospacedDigit()
                        .foregroundStyle(Theme.accent).fixedSize(horizontal: true, vertical: false)
                }
                SettingsSlider(value: value, range: range, step: step)
                    .accessibilityLabel(NuvioText.string(title))
                    .accessibilityValue(valueText(value.wrappedValue))
            }
            .padding(.horizontal, outerInsets ? 0 : 20).padding(.vertical, outerInsets ? 0 : 16)
            .disabled(!enabled).opacity(enabled ? 1 : 0.55)
            .modifier(SettingsRowHighlight(title: title))
        } else { original }
    }

    private var original: some View {
        SettingsRowLayout {
            SettingsRowLabel(title: title, subtitle: subtitle, enabled: enabled, badge: badge)
        } control: {
            HStack(spacing: 14) {
                if let ledger {
                    SettingsLedgerSlider(title: title, value: value, range: range, step: step,
                                         history: SettingsLedgerFields.field(title, in: chapter) == nil ? nil : ledger)
                    .frame(width: 118)
                    .disabled(!enabled).accessibilityLabel(title)
                } else {
                    SettingsSlider(value: value, range: range, step: step).frame(width: 180)
                        .disabled(!enabled).accessibilityLabel(title)
                }
                Text(valueText(value.wrappedValue)).font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Theme.ink2).monospacedDigit()
                    .frame(minWidth: 48, alignment: .trailing)
            }
        }
        .modifier(SettingsRowHighlight(title: title))
    }
}

private struct SettingsSlider: View {
    let value: Binding<Double>
    let range: ClosedRange<Double>
    let step: Double
    @FocusState private var focused: Bool
    @State private var hovering = false
    private var fraction: Double {
        guard range.upperBound > range.lowerBound else { return 0 }
        return min(1, max(0, (value.wrappedValue - range.lowerBound) / (range.upperBound - range.lowerBound)))
    }
    var body: some View {
        GeometryReader { geometry in
            let knob: CGFloat = Theme.isNuvio ? 20 : 16
            let thickness: CGFloat = Theme.isNuvio ? 4 : 6
            let trackWidth = max(1, geometry.size.width - knob)
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.isNuvio ? Theme.ink.opacity(0.18) : Theme.fill2).frame(height: thickness)
                Capsule().fill(Theme.isNuvio ? Theme.accent : Theme.ink2)
                    .frame(width: trackWidth * fraction + knob / 2, height: thickness)
                Circle().fill(Theme.isNuvio ? Theme.accent : Theme.ink)
                    .frame(width: knob, height: knob)
                    .fFocusRing(Circle(), isFocused: focused)
                    .offset(x: trackWidth * fraction)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { gesture in
                let position = min(1, max(0, (gesture.location.x - knob / 2) / trackWidth))
                update(range.lowerBound + position * (range.upperBound - range.lowerBound))
            })
        }
        .frame(height: 32)
        .focusable().focused($focused).focusEffectDisabled()
        .onHover { hovering = $0 }.opacity(hovering ? 0.85 : 1)
        .onMoveCommand { direction in
            if direction == .right || direction == .up { update(value.wrappedValue + step) }
            if direction == .left || direction == .down { update(value.wrappedValue - step) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityValue("\(value.wrappedValue)")
        .accessibilityAdjustableAction { direction in
            update(value.wrappedValue + (direction == .increment ? step : -step))
        }
    }
    private func update(_ proposed: Double) {
        let increment = max(step, Double.ulpOfOne)
        let snapped = range.lowerBound + ((proposed - range.lowerBound) / increment).rounded() * increment
        value.wrappedValue = min(range.upperBound, max(range.lowerBound, snapped))
    }
}

struct SettingsSegmentedControl: View {
    let options: [String]
    let selection: Binding<String>
    let label: (String) -> String
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 2) {
                ForEach(options, id: \.self) { option in
                    FilterPill(title: label(option), isOn: selection.wrappedValue == option) {
                        selection.wrappedValue = option
                    }
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            Menu {
                ForEach(options, id: \.self) { option in
                    Button(label(option)) {
                        selection.wrappedValue = option
                    }
                }
            } label: {
                Text(label(selection.wrappedValue)).font(FFont.caption.weight(.semibold))
                    .padding(.horizontal, 12).frame(minHeight: 32)
            }
            .menuStyle(.borderlessButton).fixedSize()
        }
        .pillTrack(selection.wrappedValue)
        .padding(3).modifier(SettingsValueMaterial())
    }
}

struct SettingsDangerButton: View {
    let title: String
    var confirmationTitle = "Click again to delete"
    let action: () -> Void
    @State private var armed = false
    /// Drives the fuse: the warning tint burns from full width to nothing
    /// over `Self.fuse`, then the button disarms itself.
    @State private var burnt = false
    @State private var fuseTask: Task<Void, Never>?
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let fuse: Double = 4

    var body: some View {
        Button {
            if armed { disarm(); action() } else { arm() }
        } label: {
            ZStack {
                Text(armed ? confirmationTitle : title)
                    .id(armed)
                    .transition(reduceMotion ? .opacity : .asymmetric(
                        insertion: .offset(y: 7).combined(with: .opacity).combined(with: .scale(scale: 0.96)),
                        removal: .offset(y: -7).combined(with: .opacity)))
            }
            .font(FFont.caption.weight(.semibold))
            .foregroundStyle(Theme.warn)
            .padding(.horizontal, 14).frame(minHeight: 32)
            .fixedSize(horizontal: true, vertical: false)
            .background(alignment: .leading) {
                GeometryReader { proxy in
                    Capsule().fill(Theme.warn.opacity(0.16))
                        .frame(width: armed ? proxy.size.width * (reduceMotion ? 1 : (burnt ? 0 : 1)) : 0)
                }
            }
            .clipShape(Capsule())
        }
        .buttonStyle(FButtonStyle(glassStyle: .flat))
        .focused($focused).focusEffectDisabled()
        .fFocusRing(Capsule(), isFocused: focused)
        .tint(Theme.warn)
        .animation(Motion.animation(Motion.tap, reduceMotion: reduceMotion), value: armed)
        .accessibilityHint(armed ? confirmationTitle : "Click twice to confirm")
        .onExitCommand { disarm() }
        .onDisappear { disarm() }
    }

    private func arm() {
        burnt = false
        armed = true
        fuseTask?.cancel()
        fuseTask = Task { @MainActor in
            // Let the full-width tint land before it starts to burn down.
            try? await Task.sleep(for: .milliseconds(30))
            guard !Task.isCancelled else { return }
            // VoiceOver users get as long as they need: no fuse, no timeout.
            guard !NSWorkspace.shared.isVoiceOverEnabled else { return }
            withAnimation(.linear(duration: Self.fuse)) { burnt = true }
            try? await Task.sleep(for: .seconds(Self.fuse))
            guard !Task.isCancelled else { return }
            armed = false
        }
    }

    private func disarm() {
        fuseTask?.cancel()
        fuseTask = nil
        armed = false
    }
}

struct SettingsControlGroup<Content: View>: View {
    @Environment(\.settingsLedger) private var ledger
    @ViewBuilder var content: () -> Content
    var body: some View {
        SettingsGroup {
            ForEach(subviews: content()) { row in
                row.padding(.horizontal, ledger == nil ? 20 : 0).padding(.vertical, Theme.isNuvio ? 16 : ledger == nil ? 9 : 0)
                    .frame(minHeight: ledger == nil ? 50 : 44)
            }
        }
        // Set this before resolving content into Subviews. Environment changes
        // on an already resolved Subview do not reach the original row body.
        .environment(\.settingsControlInsets, true)
    }
}

struct SettingsControlSection<Content: View>: View {
    let title: String
    var caption: String? = nil
    @ViewBuilder var content: () -> Content
    var body: some View {
        SettingsSection(title: title, caption: caption) { SettingsControlGroup(content: content) }
    }
}

struct SettingsPreferenceToggle: View {
    let title: String
    let isOn: Binding<Bool>
    init(_ title: String, isOn: Binding<Bool>) {
        self.title = title
        self.isOn = isOn
    }
    var body: some View { SettingsSwitchRow(title: title, isOn: isOn) }
}

struct SettingsPreferencePicker<Selection: Hashable, Content: View>: View {
    let title: String
    let selection: Binding<Selection>
    let content: () -> Content
    @Environment(\.settingsLedger) private var ledger
    @Environment(\.settingsEditChapter) private var chapter
    init(_ title: String, selection: Binding<Selection>, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.selection = selection
        self.content = content
    }
    var body: some View {
        SettingsStaticRow(title: title) {
            Picker(title, selection: ledgerBinding(selection, title, chapter, ledger), content: content)
                .labelsHidden().pickerStyle(.menu)
                .controlSize(ledger == nil ? .large : .regular)
                .frame(maxWidth: 280)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

struct SettingsPreferenceField: View {
    let title: String
    let text: Binding<String>
    let secure: Bool
    let onCommit: (() -> Void)?
    @FocusState private var focused: Bool

    init(_ title: String, text: Binding<String>, secure: Bool = false, onCommit: (() -> Void)? = nil) {
        self.title = title
        self.text = text
        self.secure = secure
        self.onCommit = onCommit
    }
    var body: some View {
        // A short label sits beside its field; a long one goes above it.
        let layout = title.count <= 28 ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
        layout {
            Text(NuvioText.string(title)).jbs(14, .semibold).foregroundStyle(Theme.ink)
                .frame(maxWidth: title.count <= 28 ? .infinity : nil, alignment: .leading)
            Group {
                if secure { SecureField("", text: text) }
                else { TextField("", text: text) }
            }
            .frame(maxWidth: title.count <= 28 ? 340 : .infinity)
            .textFieldStyle(.plain).font(FFont.body)
            .foregroundStyle(Theme.ink).focused($focused)
            .onSubmit { onCommit?() }
            .onChange(of: focused) { wasFocused, isFocused in
                if wasFocused && !isFocused { onCommit?() }
            }
            .padding(.horizontal, 14).frame(minHeight: 36)
            .background(Theme.ink.opacity(0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .fFocusRing(RoundedRectangle(cornerRadius: 10, style: .continuous), isFocused: focused)
            .accessibilityLabel(title)
        }
        .modifier(SettingsRowHighlight(title: title))
    }
}

/// Several independent choices on one line, for options that are one idea.
struct SettingsChipRow<Value: Hashable>: View {
    let title: String
    var subtitle: String? = nil
    let options: [(Value, String)]
    let isOn: (Value) -> Bool
    let toggle: (Value) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(NuvioText.string(title)).jbs(14, .semibold).foregroundStyle(Theme.ink)
                if let subtitle { Text(NuvioText.string(subtitle)).jbs(13).foregroundStyle(Theme.ink2) }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { chips }
                ScrollView(.horizontal, showsIndicators: false) { HStack(spacing: 6) { chips } }
            }
        }
        .modifier(SettingsRowHighlight(title: title))
    }

    private var chips: some View {
        ForEach(options, id: \.0) { value, label in
            if Theme.isNuvio {
                let selected = isOn(value)
                Button { toggle(value) } label: {
                    Text(NuvioText.string(label)).font(NuvioDesktop.font(14, .semibold))
                        .foregroundStyle(selected ? Theme.ink : Theme.ink3)
                        .padding(.horizontal, 12).frame(minHeight: 32)
                        .background(Theme.accent.opacity(selected ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 8))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(selected ? Theme.accent : Color(hex: "49454F"), lineWidth: 1)
                        }
                }
                .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
            } else {
                FilterPill(title: label, isOn: isOn(value)) { toggle(value) }
            }
        }
    }
}

/// Reorder controls that stay out of the way until the row is used.
struct SettingsOrderButtons: View {
    let name: String
    let canMoveUp: Bool
    let canMoveDown: Bool
    let move: (Int) -> Void

    var body: some View {
        HStack(spacing: 4) {
            Droplet(icon: "chevron.up", size: 32, accessibilityTitle: "Move \(name) up") { move(-1) }.disabled(!canMoveUp)
            Droplet(icon: "chevron.down", size: 32, accessibilityTitle: "Move \(name) down") { move(1) }.disabled(!canMoveDown)
        }
    }
}

struct SettingsValueRow: View {
    let title: String
    var subtitle: String? = nil
    let value: String
    var valueColor: Color = Theme.ink2
    var enabled = true
    var badge: String? = nil
    var action: (() -> Void)? = nil
    @ViewBuilder var body: some View {
        if let action, Theme.isNuvio {
            SettingsNavigationRow(title: title, subtitle: value, showsChevron: false,
                                  enabled: enabled, badge: badge, action: action)
                .accessibilityValue(value)
                .help(subtitle ?? value)
        } else if let action {
            SettingsNavigationRow(title: title, subtitle: subtitle, showsChevron: false,
                                  enabled: enabled, badge: badge,
                                  trailing: { valueText }, action: action)
        } else {
            SettingsStaticRow(title: title, subtitle: subtitle, badge: badge) { valueText }
        }
    }
    private var valueText: some View {
        HStack(spacing: 6) {
            Text(value).font(FFont.caption.weight(.semibold)).lineLimit(1)
            if action != nil { Image(systemName: "chevron.down").font(FFont.caption) }
        }
        .foregroundStyle(valueColor).padding(.horizontal, 14).frame(minHeight: 32)
        .modifier(SettingsValueMaterial())
    }
}

struct SettingsInfoRow: View {
    let text: String
    var symbol = "info.circle"
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(Theme.ink3)
            Text(NuvioText.string(text)).foregroundStyle(Theme.ink2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .font(FFont.caption).padding(20)
    }
}

@MainActor
private func ledgerBinding<Value: Equatable>(
    _ binding: Binding<Value>, _ title: String, _ chapter: SettingsChapter?, _ ledger: SettingsLedgerHistory?
) -> Binding<Value> {
    guard let ledger, SettingsLedgerFields.field(title, in: chapter) != nil else { return binding }
    return Binding(get: { binding.wrappedValue }, set: {
        if let edit = SettingsLedgerEdit.apply($0, to: binding) { ledger.record(title, edits: [edit]) }
    })
}

private struct SettingsValueMaterial: ViewModifier {
    @Environment(\.settingsLedger) private var ledger
    func body(content: Content) -> some View {
        if ledger == nil { content.fGlass(Capsule(), style: .flat) }
        else { content.background(.white.opacity(0.07), in: Capsule()) }
    }
}
