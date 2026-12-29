// Nuvio Desktop 0.1.45-beta, GPL-3.0. SwiftUI adaptation by Fastio, 2026-12-26.
// See fastio/Notices/NuvioDesktop. ProfileSwitcherTab.kt.
import SwiftUI

/// Mounted only while the switcher is open. Reuse the launch picker's
/// challenge lifecycle so a delayed response cannot switch a newer target.
struct NuvioRailProfileStack: View {
    let dismiss: () -> Void
    let add: () -> Void
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var auth = AuthStore.shared
    @State private var picker = ProfilePickerState()
    @FocusState private var focused: UUID?

    var body: some View {
        Group {
            if let challenge = picker.challenge,
               let target = settings.profiles.first(where: challenge.matches) {
                prompt(target, challenge: challenge).id(challenge.id)
            } else {
                choices
            }
        }
        .onKeyPress(.escape) {
            guard picker.challenge != nil else { return .ignored }
            back()
            return .handled
        }
        .onExitCommand(perform: back)
        .onChange(of: settings.profiles, initial: true) { _, profiles in
            picker.reconcile(profiles, active: settings.activeProfileID)
        }
        .onChange(of: auth.state.userId) { _, _ in close() }
        .onChange(of: settings.activeProfileID) { _, _ in
            if picker.challenge != nil { close() }
        }
        .onDisappear { picker.cancelPIN() }
    }

    private var choices: some View {
        VStack(spacing: 4) {
            ForEach(settings.profiles) { profile in
                let active = profile.id == settings.activeProfileID
                Button { select(profile.id) } label: {
                    HStack(spacing: 8) {
                        NuvioNavigationAvatar(profile: profile, size: 26, selected: active).frame(width: 30)
                        Text(profile.name).lineLimit(1)
                            .font(NuvioDesktop.font(12, active ? .bold : .regular))
                            .tracking(0.5)
                        Spacer(minLength: 0)
                        if profile.isLocked { Image(systemName: "lock.fill").font(.system(size: 12)) }
                    }
                    .padding(.horizontal, 8)
                    .foregroundStyle(active ? Theme.ink : Theme.ink3)
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .background(Color.white.opacity(active ? 0.15 : 0),
                                in: RoundedRectangle(cornerRadius: 12, style: .circular))
                    .contentShape(Rectangle())
                }
                .buttonStyle(NuvioNavigationFeedback(radius: 12))
                .focused($focused, equals: profile.id)
                .focusEffectDisabled()
                .fFocusRing(RoundedRectangle(cornerRadius: 12, style: .circular), isFocused: focused == profile.id)
                .accessibilityLabel(profile.name).accessibilityAddTraits(active ? .isSelected : [])
                .accessibilityValue(!active && profile.isLocked ? "PIN required" : "")
            }
            if settings.profiles.count < Profile.maxProfiles {
                Button(action: add) {
                    HStack(spacing: 8) {
                        Image(systemName: "plus").font(.system(size: 13, weight: .medium))
                            .frame(width: 30, height: 30)
                            .background(Theme.raised, in: Circle()).accessibilityHidden(true)
                        Text(NuvioText.string("Add Profile")).font(NuvioDesktop.font(12)).tracking(0.5).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(Theme.ink3).padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, minHeight: 40).contentShape(Rectangle())
                }.buttonStyle(NuvioNavigationFeedback(radius: 12))
            }
        }
        .task {
            guard NuvioInputState.shared.keyboard || NuvioInputState.shared.controller else { return }
            await Task.yield()
            guard !Task.isCancelled, picker.challenge == nil else { return }
            if case let .profile(id) = picker.selection { focused = id }
            else { focused = settings.activeProfileID }
        }
    }

    private func prompt(_ profile: Profile, challenge: ProfilePickerState.Challenge) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button(action: back) {
                    Image(systemName: "arrow.backward").font(.system(size: 16))
                        .frame(width: 30, height: 30)
                        .background(Theme.raised, in: Circle()).contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(NuvioText.string("Back"))
                Text("PIN for \(profile.name)").font(NuvioDesktop.font(11))
                    .foregroundStyle(Theme.ink3).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(profile.name)
            }
            ProfilePickerPIN(profile: profile, number: 0, onSubmit: { digits in
                guard !Task.isCancelled, picker.challenge?.id == challenge.id,
                      let current = settings.profiles.first(where: challenge.matches) else { return false }
                let accepted = try await ProfileChoice.verify(current, pin: digits)
                guard !Task.isCancelled,
                      case let .enter(live)? = picker.complete(challenge.id, accepted: accepted, in: settings.profiles)
                else { return false }
                ProfileChoice.enter(live)
                dismiss()
                return true
            }, onCancel: back, layout: .rail)
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
        .foregroundStyle(Theme.ink)
        .nuvioControllerContext(.pin)
    }

    private func select(_ id: UUID) {
        guard picker.challenge == nil else { return }
        if settings.activeProfileID == id { dismiss(); return }
        if case let .enter(current)? = picker.choose(.profile(id), in: settings.profiles) {
            ProfileChoice.enter(current)
            dismiss()
        }
    }

    private func back() {
        if picker.challenge != nil { picker.cancelPIN() }
        else { dismiss() }
    }

    private func close() {
        picker.cancelPIN()
        dismiss()
    }
}
