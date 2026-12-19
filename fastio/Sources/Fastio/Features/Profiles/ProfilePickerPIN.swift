import Accessibility
import SwiftUI

/// A single native secure field owns typing, paste, deletion and VoiceOver.
/// Its four visible marks deliberately expose only the length of the input.
struct ProfilePickerPIN: View {
    let profile: Profile
    let number: Int
    let onSubmit: (String) async throws -> Bool
    let onCancel: () -> Void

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
                field.padding(.top, 4)
            }

            ProfilePickerKeycap(text: String(number)).accessibilityHidden(true)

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
        .font(.system(size: 12))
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
            .frame(width: 112, height: 40)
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
                HStack(spacing: 12) {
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
        let stroke: Color = (filled || contrast == .increased) ? ProfilePickerStyle.ink : ProfilePickerStyle.outline
        let lineWidth: CGFloat = focused ? 1.5 : 1
        return Circle()
            .fill(filled ? ProfilePickerStyle.ink : Color.clear)
            .overlay { Circle().strokeBorder(stroke, lineWidth: lineWidth) }
            .frame(width: 12, height: 12)
    }

    private func focusField() {
        guard !recovering, (profile.pinLockedUntil ?? .distantPast) <= Date() else { return }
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
