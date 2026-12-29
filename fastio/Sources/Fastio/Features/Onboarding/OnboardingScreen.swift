import SwiftUI

/// Only the onboarding branch of AppGate can mount this view. Finishing hands
/// control back to the ordinary gate, including its profile and PIN checks.
struct OnboardingScreen: View {
    let onFinish: () -> Void
    var returnToSignIn: (() -> Void)? = nil

    @ObservedObject private var auth = AuthStore.shared
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var appearance = AppearanceStore.shared
    @ObservedObject private var restore = ProfileRestore.shared
    @State private var flow = OnboardingFlow()
    @State private var panel: OnboardingPanel?

    private var access: OnboardingAccess {
        let profile = settings.activeProfile.flatMap { profile in
            AppGateView.mayEnter(profile: profile, confirmedID: settings.sessionProfileID,
                                 profileCount: settings.profiles.count,
                                 rememberLast: appearance.settings.rememberLastProfile) ? profile.id : nil
        }
        return OnboardingAccess(owner: auth.state.userId, profile: profile,
                                restoring: restore.isRestoring || auth.isBusy)
    }

    private var step: OnboardingStep { flow.visibleStep(access) }

    var body: some View {
        Group {
            switch step {
            case .account:
                OnboardingAccountPage(session: auth.state, busy: auth.isBusy, perform: perform,
                                      returnToSignIn: returnToSignIn)
            case .profile:
                OnboardingProfilePage(profile: settings.activeProfile, count: settings.profiles.count,
                                      permitted: access.availableProfile != nil, restoring: access.restoring,
                                      restoreFailed: !auth.state.isAnonymous && restore.errorMessage != nil,
                                      remember: $appearance.settings.rememberLastProfile, perform: perform)
            case .sources:
                OnboardingLiveSources(profile: access.availableProfile, perform: perform)
            case .tracking:
                if let profile = access.availableProfile {
                    OnboardingLiveTracking(profile: profile, perform: perform).id(profile)
                }
            }
        }
        .onChange(of: access, initial: true) { previous, current in
            if panel != nil && (previous.owner != current.owner || previous.profile != current.profile ||
                (current.restoring && panel != .account && panel != .link)) {
                panel = nil
            }
            var next = flow
            next.reconcile(current)
            if flow != next { flow = next }
        }
        .sheet(item: $panel, onDismiss: stopPendingLink) { destination in
            destinationView(destination)
                .preferredColorScheme(.dark)
        }
        .onDisappear(perform: stopPendingLink)
    }

    private func perform(_ action: OnboardingAction) {
        guard !SnapshotHarness.isActive, !IsolatedRun.isActive, panel == nil else { return }
        switch action {
        case .show(let destination):
            guard !auth.isBusy else { return }
            panel = destination
        case .guest:
            guard auth.state == .unauthenticated, !auth.isBusy else { return }
            stopPendingLink()
            auth.signInAnonymously()
        case .back:
            flow.back()
        case .advance:
            advance()
        case .skip:
            if flow.skip(access) == .finish { onFinish() }
        }
    }

    private func advance() {
        switch flow.advance(access) {
        case .stay: break
        case .chooseProfile: panel = .profiles
        case .finish: onFinish()
        }
    }

    private func stopPendingLink() {
        guard !auth.state.isLoggedIn, auth.deviceLink != .idle else { return }
        auth.cancelDeviceLink()
    }

    private func closePanel() { panel = nil }

    @ViewBuilder
    private func destinationView(_ destination: OnboardingPanel) -> some View {
        switch destination {
        case .account:
            AccountScreen()
                .frame(width: 620, height: 580)
                .interactiveDismissDisabled(auth.isBusy)
        case .link:
            if !auth.state.isLoggedIn { OnboardingDeviceLink(close: closePanel) }
        case .profiles:
            if step == .profile {
                VStack(spacing: 0) {
                    ProfilesScreen(onSelect: {
                        panel = nil
                        advance()
                    })
                    Button("Back", action: closePanel).padding(.bottom, 20)
                }
                .frame(width: 860, height: 580)
                .background(OnboardingInk.canvas)
            }
        case .editor:
            if step == .profile, let id = access.availableProfile {
                VStack(spacing: 0) {
                    ScrollView {
                        ProfilesScreen(embedded: true, onSelect: closePanel, startsManaging: true)
                            .environment(\.settingsRowTarget, "profile-\(id)")
                            .environment(\.settingsContentWidth, 672)
                            .padding(24)
                    }
                    Button("Back to setup", action: closePanel).padding(.vertical, 16)
                }
                .frame(width: 720, height: 580)
                .background(Theme.canvas)
            }
        default:
            if let id = access.availableProfile, flow.selectedProfile == id,
               step == .sources || step == .tracking {
                service(destination).id(id)
            }
        }
    }

    @ViewBuilder
    private func service(_ destination: OnboardingPanel) -> some View {
        switch destination {
        case .addons:
            AddonsSettingsScreen(onBack: closePanel).frame(width: 760, height: 580)
        case .debrid:
            DebridSettingsScreen(onBack: closePanel).frame(width: 760, height: 580)
        case .stremio:
            StremioImportSheet()
        case .tracking:
            let configured = TrackingCredentialStore.shared.credentials.hasCredentials(for: .trakt)
            TrackingSettingsView(onBack: closePanel)
                .environment(\.settingsRowTarget, configured ? nil : "Trakt client ID")
                .frame(width: 760, height: 580)
        case .letterboxd, .moctale:
            IntegrationsSettingsScreen(onBack: closePanel, onOpenDebrid: { panel = .debrid })
                .environment(\.settingsRowTarget, destination.rawValue)
                .frame(width: 760, height: 580)
        default:
            EmptyView()
        }
    }
}

private struct OnboardingLiveSources: View {
    let profile: UUID?
    let perform: (OnboardingAction) -> Void
    @ObservedObject private var addons = AddonStore.shared
    @ObservedObject private var debrid = DebridStore.shared

    var body: some View {
        let sources = OnboardingSources(addons: addons.addons, debrid: debrid.settings)
        let scope = CloudLibraryScope(profile: profile, settings: debrid.settings)
        let facts = sources.torBoxConfigured ? IntegrationsDebridDiagnostics.shared.facts(for: scope)
                                            : IntegrationsDebridFacts()
        OnboardingSourcePage(sources: sources, diagnostics: facts, perform: perform)
    }
}

private struct OnboardingLiveTracking: View {
    let profile: UUID
    let perform: (OnboardingAction) -> Void
    @ObservedObject private var tracking = TrackingCredentialStore.shared
    @ObservedObject private var library = LibraryStore.shared
    @ObservedObject private var settings = Settings.shared

    var body: some View {
        let state = tracking.state(for: .trakt, profileID: profile.uuidString)
        let label = state.isAuthenticated ? (state.enabled ? "Connected" : "Paused") : nil
        let matches = LibraryStore.fileURL == ProfileLibraryStorage.file("library", profileID: profile)
        let receipt = IntegrationsMoctaleReceipts.shared.receipt(for: profile)
        OnboardingTrackingPage(trakt: label, diary: settings.perProfile[profile.uuidString]?.letterboxdUsername ?? "",
                               library: matches ? library.items : [], lastImport: receipt?.summary, perform: perform)
    }
}

struct OnboardingDeviceLink: View {
    let close: () -> Void
    @ObservedObject private var auth = AuthStore.shared

    private var completing: Bool {
        if case .waiting(_, _, let completing) = auth.deviceLink { return completing }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text(NuvioText.string("Link this Mac")).jbs(28, .semibold).accessibilityAddTraits(.isHeader)
            switch auth.deviceLink {
            case .idle, .starting:
                FLoader(label: "Getting a code")
            case .waiting(let code, let address, _):
                Text(code).font(.system(size: 34, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled).privacySensitive()
                Text("Enter this code at \(address) on another device.")
                    .textSelection(.enabled).privacySensitive().foregroundStyle(OnboardingInk.secondary)
                if completing { FLoader(label: "Completing sign in") }
            case .failed:
                Text("Couldn’t get a link code. Check your connection and try again.").foregroundStyle(Theme.warn)
                Button("Retry") { auth.startDeviceLink() }
            }
            Button("Cancel") {
                auth.cancelDeviceLink()
                close()
            }
            .keyboardShortcut(.cancelAction)
            .disabled(completing)
        }
        .padding(32)
        .frame(width: 460, alignment: .leading)
        .background(OnboardingInk.canvas)
        .foregroundStyle(OnboardingInk.primary)
        .interactiveDismissDisabled(completing)
        .onAppear {
            guard !SnapshotHarness.isActive, !IsolatedRun.isActive, auth.state == .unauthenticated,
                  auth.deviceLink == .idle else { return }
            auth.startDeviceLink()
        }
    }
}
