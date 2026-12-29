import Combine
import CoreSpotlight
import SwiftUI

// MARK: - Startup gate (stage5 P0)
//
// Resolves Loading -> Auth -> Who's watching -> Main. Auto-select follows the
// source order: remembered profile without a PIN enters directly, then a
// single unlocked profile; a PIN profile always shows the picker. The gate
// never touches local data when the account changes.

struct AppGateView: View {
    private let onInteractiveRoute: @MainActor () -> Void

    init(onInteractiveRoute: @escaping @MainActor () -> Void = {}) {
        self.onInteractiveRoute = onInteractiveRoute
    }

    @ObservedObject private var auth = AuthStore.shared
    @ObservedObject private var onboarding = OnboardingLaunch.shared
    @ObservedObject private var settings = Settings.shared

    @ObservedObject private var appearance = AppearanceStore.shared
    @State private var offline = false
    @State private var guidedSetup = false
    @State private var titleLinks = TitleLinkInbox()

    @State private var pendingUtility: UtilityDeepLink?

    private var titleProfile: UUID? { stage == .main ? settings.activeProfileID : nil }

    enum Stage: Equatable {
        case loading, onboarding, auth, profiles, main
    }

    private var stage: Stage {
        Self.route(session: auth.state, firstRun: onboarding.isPresented,
                   nuvio: Theme.isNuvio, guidedSetup: guidedSetup, offline: offline,
                   canEnter: autoProfile != nil)
    }

    /// The Desktop interface offers setup from sign-in. Once chosen, the
    /// four-step flow owns the gate across both guest and account sign-in.
    static func route(session: AuthState, firstRun: Bool, nuvio: Bool, guidedSetup: Bool,
                      offline: Bool, canEnter: @autoclosure () -> Bool) -> Stage {
        guard session != .loading else { return .loading }
        if offline && !session.isLoggedIn { return canEnter() ? .main : .profiles }
        if guidedSetup || (firstRun && !nuvio) { return .onboarding }
        guard session.isLoggedIn else { return .auth }
        return canEnter() ? .main : .profiles
    }

    /// Remembered profile wins, then a single profile. A locked profile always
    /// needs the picker even when it is the only/remembered one.
    private var autoProfile: Profile? {
        guard let active = settings.activeProfile else { return nil }
        return Self.mayEnter(profile: active, confirmedID: settings.sessionProfileID,
            profileCount: settings.profiles.count, rememberLast: settings.appearance.rememberLastProfile)
            ? active : nil
    }

    static func mayEnter(profile: Profile, confirmedID: UUID?, profileCount: Int, rememberLast: Bool) -> Bool {
        if confirmedID == profile.id { return true }
        return !profile.isLocked && (rememberLast || profileCount == 1)
    }

    var body: some View {
        Group {
            switch stage {
            case .loading:
                if Theme.isNuvio { NuvioLaunchMark() }
                else { loadingView }
            case .onboarding:
                OnboardingScreen(onFinish: {
                    onboarding.finish()
                    guidedSetup = false
                }, returnToSignIn: guidedSetup ? { guidedSetup = false } : nil)
            case .auth:
                if Theme.isNuvio {
                    NuvioAccountGate(firstRun: onboarding.isPresented,
                                     hasLocalProfiles: !settings.profiles.isEmpty,
                                     useLocalProfiles: { offline = true },
                                     openSetup: { guidedSetup = true })
                } else { authView }
            case .profiles: profilePicker
            case .main:
                AppShell()
                    .id(settings.activeProfileID)
                    .sheet(item: $titleLinks.presented) { link in
                        DetailSheetPage {
                            NavigationStack {
                                DetailScreen(item: MediaItem(id: link.contentID, type: link.type, name: link.contentID))
                            }
                        }
                    }
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.canvas)
        .onChange(of: stage, initial: true) { _, route in
            if route != .loading { onInteractiveRoute() }
        }
        .onOpenURL { url in
            if let utility = UtilityDeepLink(url) {
                titleLinks = TitleLinkInbox()
                pendingUtility = utility
                openPendingUtility(profile: titleProfile)
            } else if TitleDeepLink(url) != nil {
                pendingUtility = nil
                titleLinks.receive(url, profile: titleProfile)
            }
        }
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            guard let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
                  let command = ShortcutCommand(spotlightIdentifier: id) else { return }
            Task { await ShortcutRouter.shared.perform(command) }
        }
        // Runs once at appear and on each gate change; queued Siri/notification
        // commands land only after a profile's shell exists.
        .task(id: titleProfile) {
            let previous = LiveShortcutActions.gateProfile
            LiveShortcutActions.gateProfile = titleProfile
            if let previous, let titleProfile, previous != titleProfile { ShortcutRouter.shared.discardPending() }
            await ShortcutRouter.shared.deliverPending()
        }
        .onChange(of: titleProfile) { _, profile in
            NuvioResumeSession.invalidate()
            titleLinks.profileChanged(to: profile)
            AppNavigator.shared.partyInvitation = nil
            AppNavigator.shared.addonInvitation = nil
            openPendingUtility(profile: profile)
        }
        .onReceive(PlayerBridge.shared.$isRunning.removeDuplicates()) { running in
            NuvioResumeSession.playbackChanged(running)
        }
        .onChange(of: auth.state.userId) { _, _ in
            NuvioResumeSession.invalidate()
            settings.clearProfileSession()
            offline = false
            if auth.state.isLoggedIn && Theme.isNuvio && !guidedSetup { onboarding.finish() }
        }
        .task(id: appearance.settings.dockIcon) { appearance.settings.dockIcon.apply() }
        .environment(\.catalogCardStyle, settings.posters)
        .modifier(NuvioLanguageHost())
        .preferredColorScheme(.dark)
    }

    private func openPendingUtility(profile: UUID?) {
        guard let profile, let link = pendingUtility else { return }
        pendingUtility = nil
        switch link {
        case .downloads: AppNavigator.shared.requestedTab = .downloads
        case .addon(let address):
            AppNavigator.shared.addonInvitation = (profile, address)
            AppNavigator.shared.requestedSettings = .addons
            AppNavigator.shared.requestedTab = .settings
        case .party(let code):
            AppNavigator.shared.partyInvitation = (profile, code)
            AppNavigator.shared.requestedTab = .party
        }
    }

    private var loadingView: some View {
        VStack(spacing: 16) {
            FLoader(size: .large)
            Text("Starting fastio…")
                .font(FFont.caption)
                .foregroundStyle(Theme.ink2)
        }
    }

    private var authView: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 1000
            AnyLayout(wide ? AnyLayout(HStackLayout(alignment: .center, spacing: 72))
                      : AnyLayout(VStackLayout(alignment: .leading, spacing: 20))) {
                VStack(alignment: .leading, spacing: 18) {
                    FastioMark(size: wide ? 96 : 56).accessibilityHidden(true)
                    if wide {
                        Text("Fastio").jbs(64, .bold).tracking(-2).foregroundStyle(Theme.ink)
                        Text("Your addons, your library, one native player.")
                            .jbs(18).foregroundStyle(Theme.ink2)
                            .frame(maxWidth: 320, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !settings.profiles.isEmpty && !auth.state.isLoggedIn {
                        PillButton(title: "Use profiles on this Mac", icon: "person.2", height: 40) { offline = true }
                    }
                }
                AccountScreen(embedded: true)
                    .frame(maxWidth: 520)
            }
            .padding(.horizontal, 48)
            .padding(.vertical, wide ? 0 : 40)
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: wide ? .center : .top)
        }
    }

    /// v3: the launch picker is the shared Profiles screen (its own PIN sheet,
    /// inline editor). `onSelect` fires only after a selection or PIN unlock.
    private var profilePicker: some View {
        ProfilesScreen(onSelect: {})
            .overlay(alignment: .bottom) {
                if !auth.state.isLoggedIn {
                    PillButton(title: "Sign in", icon: "person.crop.circle") { offline = false }
                        .padding(.bottom, 32)
                }
            }
            .transition(.opacity.animation(.easeOut(duration: 0.16)))
    }
}
