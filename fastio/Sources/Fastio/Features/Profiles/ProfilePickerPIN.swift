import Accessibility
import SwiftUI

/// PinEntryDialog.kt and ProfileSwitcherTab.kt share the input mechanism
/// but use different targets. The sidebar already scales its whole column.
struct NuvioPINLayout: Equatable {
    let key: CGFloat
    let gap: CGFloat
    let digit: CGFloat
    let dot: CGFloat
    let dotGap: CGFloat
    let fieldHeight: CGFloat
    let top: CGFloat
    let keypadTop: CGFloat

    static let standard = Self(key: 48, gap: 8, digit: 20, dot: 12, dotGap: 12,
                               fieldHeight: 40, top: 4, keypadTop: 12)
    static let rail = Self(key: 30, gap: 6, digit: 14, dot: 8, dotGap: 6,
                           fieldHeight: 20, top: 4, keypadTop: 2)

    static func dialog(_ dp: CGFloat) -> Self {
        Self(key: 64 * dp, gap: 12 * dp, digit: 30 * dp, dot: 16 * dp, dotGap: 16 * dp,
             fieldHeight: 40 * dp, top: 16 * dp, keypadTop: 16 * dp)
    }

    var fieldWidth: CGFloat { max(dot * 4 + dotGap * 3 + 12, self == .rail ? 72 : 112) }
    var keyWidth: CGFloat { key * 3 + gap * 2 }
}

/// A single native secure field owns typing, paste, deletion and VoiceOver.
/// Its four visible marks deliberately expose only the length of the input.
struct ProfilePickerPIN: View {
    let profile: Profile
    let number: Int
    let onSubmit: (String) async throws -> Bool
    let onCancel: () -> Void
    var layout: NuvioPINLayout = .standard

    @State private var pin = ""
    @State private var error: String?
    @State private var verification: Task<Void, Never>?
    @State private var recovering = false
    @State private var now = Date()
    @FocusState private var focused: Bool
    @AccessibilityFocusState private var reading: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(spacing: 0) {
            if let until = profile.pinLockedUntil, until > now {
                VStack(spacing: 4) {
                    Text("Too many attempts")
                        .accessibilityLabel("Too many attempts for \(profile.name)")
                    ProfileLockoutLabel(until: until)
                }
                .foregroundStyle(Theme.warn)
                .padding(.top, 12)
                .task(id: until) {
                    do { try await Task.sleep(for: .seconds(max(0, until.timeIntervalSinceNow))) }
                    catch { return }
                    if error != nil { error = nil }
                    now = Date()
                }
            } else {
                field.padding(.top, layout.top)
            }

            if Theme.isNuvio && (profile.pinLockedUntil ?? .distantPast) <= now {
                NuvioPINKeypad(digit: { update(pin + $0) }, erase: { update(String(pin.dropLast())) }, layout: layout)
                    .disabled(verification != nil || recovering)
                    .padding(.top, layout.keypadTop)
                    .onChange(of: NuvioInputState.shared.controller) { _, active in
                        if !active { focusField() }
                    }
            }

            if !Theme.isNuvio { ProfilePickerKeycap(text: String(number)).accessibilityHidden(true) }

            if verification != nil {
                Text("Checking PIN…").padding(.top, 8)
            } else if let error, (profile.pinLockedUntil ?? .distantPast) <= now {
                Text(error).foregroundStyle(Theme.warn).padding(.top, 8)
            }

            if ProfileChoice.canRecover(profile) {
                Button("Forgot PIN?") {
                    reset()
                    recovering = true
                }
                .buttonStyle(.link)
                .disabled(verification != nil)
                .padding(.top, 8)
            } else if profile.pinHash == nil, profile.profileIndex != nil, profile.remoteOwnerID == nil {
                Text("Restore profiles from your signed-in account to recover this PIN.")
                    .foregroundStyle(ProfilePickerStyle.secondary)
                    .padding(.top, 8)
            }
        }
        .font(Theme.isNuvio ? NuvioDesktop.font(layout == .rail ? 11 : 14) : .system(size: 12))
        .fixedSize(horizontal: false, vertical: true)
        .multilineTextAlignment(.center)
        .sheet(isPresented: $recovering, onDismiss: focusField) {
            if ProfileChoice.canRecover(profile) {
                ProfilePINRecoverySheet(profile: profile, recovered: onCancel)
            }
        }
        .onDisappear { reset() }
    }

    private var field: some View {
        SecureField("", text: Binding(get: { pin }, set: update))
            .textFieldStyle(.plain)
            .foregroundStyle(.clear)
            .tint(.clear)
            .frame(width: layout.fieldWidth, height: layout.fieldHeight)
            .focusEffectDisabled()
            .focused($focused)
            .accessibilityFocused($reading)
            .accessibilityLabel("4-digit PIN for \(profile.name)")
            .accessibilityValue("\(pin.count) of 4 digits entered")
            .accessibilityHint("Checks automatically after four digits. Press Escape to go back.")
            .accessibilityIdentifier("profile-picker-pin")
            .privacySensitive()
            .onSubmit { submit(pin) }
            .overlay {
                HStack(spacing: layout.dotGap) {
                    ForEach(0..<4, id: \.self) { index in
                        dot(filled: index < pin.count)
                    }
                }
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            }
            .task { focusField() }
    }

    private func dot(filled: Bool) -> some View {
        let ink = Theme.isNuvio ? Theme.accent : ProfilePickerStyle.ink
        let outline = Theme.isNuvio ? Theme.ink3 : ProfilePickerStyle.outline
        let highlight = Theme.isNuvio && error != nil ? Theme.error : ink
        let stroke: Color = (filled || contrast == .increased || error != nil) ? highlight : outline
        let lineWidth: CGFloat = layout.dot >= 16 ? layout.dot / 8 : (focused ? 1.5 : 1)
        return Circle()
            .fill(filled ? highlight : Color.clear)
            .overlay { Circle().strokeBorder(stroke, lineWidth: lineWidth) }
            .frame(width: layout.dot, height: layout.dot)
    }

    private func focusField() {
        guard !recovering, (profile.pinLockedUntil ?? .distantPast) <= Date(),
              !Theme.isNuvio || !NuvioInputState.shared.controller else { return }
        if !focused { focused = true }
        if !reading { reading = true }
    }

    private func update(_ value: String) {
        guard verification == nil, !recovering, (profile.pinLockedUntil ?? .distantPast) <= Date() else { return }
        let digits = ProfilePickerState.digits(value)
        guard digits != pin else { return }
        pin = digits
        if error != nil { error = nil }
        if digits.count == 4 { submit(digits) }
    }

    private func submit(_ entered: String) {
        guard verification == nil, !recovering, entered.count == 4,
              (profile.pinLockedUntil ?? .distantPast) <= Date() else { return }
        verification = Task { @MainActor in
            defer { verification = nil }
            guard !Task.isCancelled else { return }
            let message: String
            do {
                if try await onSubmit(entered) { return }
                message = "Incorrect PIN"
            } catch {
                message = (error as? ProfileChoice.VerificationError)?.localizedDescription
                    ?? "Couldn’t verify this PIN. Check your connection and try again."
            }
            guard !Task.isCancelled else { return }
            pin = ""
            error = message
            AccessibilityNotification.Announcement(message).post()
            focusField()
        }
    }

    private func reset() {
        verification?.cancel()
        if !pin.isEmpty { pin = "" }
        if error != nil { error = nil }
    }
}

// PinKeypad from Nuvio Desktop 0.1.45-beta. The secure field remains
// the sole owner of input and existing lockout, recovery and verification.
struct NuvioPINKeypad: View {
    let digit: (String) -> Void
    let erase: () -> Void
    var layout: NuvioPINLayout = .standard
    @FocusState private var focused: Int?
    @Environment(\.layoutDirection) private var direction
    private static let keys = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "", "0", "⌫"]

    static func next(_ index: Int, direction: MoveCommandDirection, rtl: Bool = false) -> Int {
        guard keys.indices.contains(index), !keys[index].isEmpty else { return 4 }
        let step: Int
        switch direction {
        case .up: step = -3
        case .down: step = 3
        case .left: step = rtl ? 1 : -1
        case .right: step = rtl ? -1 : 1
        @unknown default: return index
        }
        let target = index + step
        guard keys.indices.contains(target), abs(step) == 3 || target / 3 == index / 3 else { return index }
        if target == 9 && step == 3 { return 10 }
        return keys[target].isEmpty ? index : target
    }

    var body: some View {
        VStack(spacing: layout.gap) {
            ForEach(0..<4, id: \.self) { row in
                HStack(spacing: layout.gap) {
                    ForEach(0..<3, id: \.self) { col in
                        key(row * 3 + col)
                    }
                }
            }
        }
        .privacySensitive()
        .onChange(of: NuvioInputState.shared.controller, initial: true) { _, active in
            if active && focused == nil { focused = 4 }
        }
        .background {
            Button("", action: erase).keyboardShortcut(KeyEquivalent("\u{F70D}"), modifiers: .shift)
                .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
        }
    }

    @ViewBuilder private func key(_ index: Int) -> some View {
        let value = Self.keys[index]
        if value.isEmpty {
            Color.clear.frame(width: layout.key, height: layout.key).accessibilityHidden(true)
        } else {
            Button { press(index) } label: {
                Group {
                    if index == 11 { Image(systemName: "delete.backward").font(.system(size: max(14, layout.key * 0.375))) }
                    else { Text(value).font(NuvioDesktop.font(layout.digit).weight(.medium)) }
                }
                .foregroundStyle(Theme.ink)
                .frame(width: layout.key, height: layout.key)
                .background(Theme.raised, in: Circle()).contentShape(Circle())
            }
            .buttonStyle(.plain).focusEffectDisabled().focused($focused, equals: index)
            .fFocusRing(Circle(), isFocused: focused == index)
            .accessibilityLabel(index == 11 ? NuvioText.string("Backspace") : value)
            .onKeyPress(.return) { press(index); return .handled }
            .onMoveCommand { motion in
                let next = Self.next(index, direction: motion, rtl: direction == .rightToLeft)
                if focused != next { focused = next }
            }
        }
    }

    private func press(_ index: Int) {
        if index == 11 { erase() }
        else if !Self.keys[index].isEmpty { digit(Self.keys[index]) }
    }
}
