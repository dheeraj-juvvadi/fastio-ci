import SwiftUI

/// Profile commands run on the main actor so a successful switch closes the
/// outgoing player before changing the destination of progress writes.
@MainActor
enum ProfileChoice {
    static func enter(_ profile: Profile) {
        let settings = Settings.shared
        if settings.activeProfileID != profile.id {
            PlayerBridge.shared.flushProgress()
            PlayerBridge.shared.stop()
        }
        settings.activateProfile(id: profile.id)
    }

    struct Verification: Decodable {
        let unlocked: Bool
        let retry_after_seconds: Int?
    }

    static func verify(_ profile: Profile, pin: String) async throws -> Bool {
        let settings = Settings.shared
        guard let current = settings.profiles.first(where: { $0.id == profile.id }),
              current.isLocked, settings.pinLockRemaining(id: current.id) == 0 else { return false }
        if current.pinHash != nil { return settings.verifyLocalProfilePIN(id: current.id, pin: pin) }
        let account = AuthStore.shared.state.userId
        guard let account, let index = current.profileIndex,
              let token = await AuthStore.shared.currentAccessToken() else { throw VerificationError.signIn }
        if current.remoteOwnerID != nil || current.remoteOwnerBackend != nil {
            guard ProfilePINRecovery.owns(current, account: account, anonymous: AuthStore.shared.state.isAnonymous),
                  await SupabaseClient.shared.configuration().normalizedBackendURL == current.remoteOwnerBackend,
                  AuthStore.shared.state.userId == account else { throw VerificationError.signIn }
        }
        let data = try await SupabaseClient.shared.rpc("verify_profile_pin",
            params: ["p_profile_id": index, "p_pin": pin], accessToken: token)
        let decoder = JSONDecoder()
        let result: Verification
        if let row = try? decoder.decode(Verification.self, from: data) { result = row }
        else if let row = try decoder.decode([Verification].self, from: data).first { result = row }
        else { throw VerificationError.unavailable }
        guard !Task.isCancelled, AuthStore.shared.state.userId == account,
              let row = settings.profiles.firstIndex(where: { $0.id == current.id }),
              settings.profiles[row].profileIndex == index else { return false }
        if !result.unlocked, let delay = result.retry_after_seconds, delay > 0 {
            settings.profiles[row].pinLockedUntil = Date().addingTimeInterval(TimeInterval(delay))
        }
        return result.unlocked
    }

    enum VerificationError: LocalizedError {
        case signIn, unavailable
        var errorDescription: String? {
            switch self {
            case .signIn: "Sign in to verify this account profile’s PIN."
            case .unavailable: "Couldn’t verify the PIN. Try again."
            }
        }
    }
}

struct ProfileSwitcherSheet: View {
    let onManage: () -> Void
    var onOpenAccount: (() -> Void)? = nil
    @ObservedObject private var settings = Settings.shared
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: UUID?
    @State private var pinTarget: Profile?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("Switch profile").font(FFont.page)
                Spacer()
                Droplet(icon: "xmark", size: 32, accessibilityTitle: "Close profile switcher") { dismiss() }
            }
            VStack(spacing: 4) {
                ForEach(settings.profiles) { profile in
                    let active = settings.activeProfileID == profile.id
                    Button { select(profile) } label: {
                        HStack(spacing: 16) {
                            ProfileAvatarView(profile: profile, size: 48)
                            Text(profile.name).font(FFont.body.weight(.semibold)).lineLimit(2)
                            Spacer()
                            if active { Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.lamp) }
                            if profile.isLocked { Image(systemName: "lock.fill").foregroundStyle(Theme.ink3) }
                        }
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Color(hex: profile.avatarColorHex).opacity(active ? 0.16 : 0), in: RoundedRectangle(cornerRadius: 15))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).focused($focused, equals: profile.id)
                    .focusEffectDisabled().fFocusRing(RoundedRectangle(cornerRadius: 15), isFocused: focused == profile.id)
                    .accessibilityLabel(profile.name)
                    .accessibilityValue([active ? "Current profile" : nil, profile.isLocked ? "PIN protected" : nil].compactMap { $0 }.joined(separator: ", "))
                    .accessibilityIdentifier("switch-profile-\(profile.id.uuidString)")
                    .onMoveCommand { move($0, from: profile.id) }
                }
            }
            Divider()
            HStack {
                PillButton(title: "Manage profiles", icon: "pencil", height: 32) { dismiss(); onManage() }
                Spacer()
                if let onOpenAccount { PillButton(title: "Account", height: 32) { dismiss(); onOpenAccount() } }
            }
        }
        .padding(24).frame(width: 410)
        .foregroundStyle(Theme.ink).background(Theme.canvas).artContext(false)
        .preferredColorScheme(.dark)
        .onAppear { focused = settings.activeProfileID }
        .onExitCommand { dismiss() }
        .sheet(item: $pinTarget) { target in
            PINEntrySheet(title: target.name, prompt: "Enter your 4-digit PIN", onSubmit: { entered in
                guard try await ProfileChoice.verify(target, pin: entered), !Task.isCancelled else { return false }
                ProfileChoice.enter(target)
                pinTarget = nil
                dismiss()
                return true
            }, onCancel: { pinTarget = nil }, lockedUntil: settings.profiles.first(where: { $0.id == target.id })?.pinLockedUntil, recoveryProfile: target)
        }
    }

    private func move(_ direction: MoveCommandDirection, from id: UUID) {
        guard let index = settings.profiles.firstIndex(where: { $0.id == id }) else { return }
        let offset: Int
        switch direction {
        case .up: offset = -1
        case .down: offset = 1
        default: return
        }
        let next = min(settings.profiles.count - 1, max(0, index + offset))
        focused = settings.profiles[next].id
    }

    private func select(_ profile: Profile) {
        if settings.activeProfileID == profile.id { dismiss(); return }
        if profile.isLocked { pinTarget = profile; return }
        ProfileChoice.enter(profile)
        dismiss()
    }
}
