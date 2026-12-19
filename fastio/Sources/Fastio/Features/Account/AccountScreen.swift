import SwiftUI

// MARK: - Account sheet
//
// Port of the Nuvio account surface: email/password sign in, account creation,
// guest mode (local anonymous UUID, exactly as AuthRepository does it),
// device-link (start_device_login_session → poll_tv_login_session →
// tv-logins-exchange) and "Restore profiles from account".

struct AccountScreen: View {
    /// Full-window startup gate mode: no dismiss button, roomier frame.
    var embedded: Bool = false
    enum LedgerPart { case account, leave }
    var ledgerPart: LedgerPart? = nil
    @ObservedObject private var auth = AuthStore.shared
    @ObservedObject private var restore = ProfileRestore.shared

    @Environment(\.dismiss) private var dismiss
    @Environment(\.settingsRowTarget) private var rowTarget
    @State private var showsServer = false
    @State private var email = ""
    @State private var password = ""
    private enum CredentialField: Hashable { case email, password }
    @FocusState private var focusedField: CredentialField?

    private var credentialsReady: Bool {
        !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty
    }

    var body: some View {
        if let ledgerPart {
            if ledgerPart == .leave {
                leaveSection
            } else {
                VStack(alignment: .leading, spacing: 24) {
                    accountContent
                    SupporterMembershipSection()
                }
            }
        } else {
            standalone
        }
    }

    @ViewBuilder private var leaveSection: some View {
        SettingsSection(title: "Leave") {
            if case .authenticated(_, _, let anonymous) = auth.state {
                SettingsGroup {
                    SettingsStaticRow(title: "Sign Out", subtitle: "This Mac") { signOutButton }
                }
                if !anonymous { AccountDangerZoneSection() }
            } else {
                SettingsGroup { SettingsValueRow(title: "Status", value: "Signed out") }
            }
        }
    }

    @ViewBuilder private var accountContent: some View {
        switch auth.state {
        case .authenticated(_, let email, let anonymous):
            signedInSection(email: email, isAnonymous: anonymous)
        case .loading:
            HStack(spacing: 10) {
                FLoader()
                Text("Checking account…").foregroundStyle(Theme.ink2)
            }
        case .unauthenticated:
            authSection
        }
    }

    private var standalone: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            ScrollViewReader { proxy in
                ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    accountContent
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
                }
                .task(id: rowTarget) {
                    guard let rowTarget else { return }
                    await Task.yield()
                    proxy.scrollTo(rowTarget, anchor: .center)
                }
            }
        }
        .frame(minWidth: embedded ? 380 : 460, maxWidth: 760, minHeight: embedded ? 0 : 420)
        .frame(maxHeight: embedded && !auth.state.isLoggedIn ? 660 : nil)
        .background(Theme.canvas, in: RoundedRectangle(cornerRadius: embedded ? 0 : 28, style: .continuous))
        .preferredColorScheme(.dark)
        .artContext(false)
        .buttonStyle(.glass)
        .tint(Theme.ink)
        .onExitCommand { if !embedded { dismiss() } }
    }

    // MARK: Chrome

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(embedded && !auth.state.isLoggedIn ? "Sign in" : "Account")
                    .jbs(34, .bold).tracking(-0.8)
                    .foregroundStyle(Theme.ink)
                Text("Sync profiles, addons and debrid across devices")
                    .font(FFont.body)
                    .foregroundStyle(Theme.ink2)
            }
            Spacer()
            if !embedded {
                Droplet(icon: "xmark", size: 32, accessibilityTitle: "Close account") { dismiss() }
            }
        }
        .padding(24)
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fGlass(RoundedRectangle(cornerRadius: 18, style: .continuous), style: .flat)
    }

    private func field(_ title: String, text: Binding<String>, secure: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .jbs(13, .semibold)
                .foregroundStyle(Theme.ink2)
            Group {
                if secure {
                    SecureField("", text: text)
                } else {
                    TextField("", text: text)
                }
            }
            .textFieldStyle(.plain)
            .font(FFont.body)
            .foregroundStyle(Theme.ink)
            .focused($focusedField, equals: secure ? .password : .email)
            .submitLabel(secure ? .go : .next)
            .onSubmit {
                if secure { signIn() }
                else { focusedField = .password }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(Theme.ink.opacity(0.07), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .fFocusRing(RoundedRectangle(cornerRadius: 12, style: .continuous), isFocused: focusedField == (secure ? .password : .email))
            .accessibilityLabel(title)
        }
        .modifier(SettingsRowHighlight(title: title))
    }

    private func primaryButton(_ title: String, systemImage: String? = nil, action: @escaping () -> Void) -> some View {
        PillButton(title: title, icon: systemImage, isOn: true, action: action)
            .disabled(auth.isBusy)
            .modifier(SettingsRowHighlight(title: title))
    }

    private func secondaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        PillButton(title: title, action: action)
            .disabled(auth.isBusy)
            .modifier(SettingsRowHighlight(title: title))
    }

    // MARK: Auth

    @ViewBuilder
    private var authSection: some View {
        VStack(alignment: .leading, spacing: 28) {
            VStack(alignment: .leading, spacing: 14) {
                field("Email", text: $email)
                field("Password", text: $password, secure: true)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { credentialActions }
                    VStack(alignment: .leading, spacing: 10) { credentialActions }
                }
                .padding(.top, 4)
                if auth.isBusy {
                    HStack(spacing: 8) {
                        FLoader()
                        Text("Working…").font(FFont.caption).foregroundStyle(Theme.ink2)
                    }
                }
                if let error = auth.errorMessage {
                    Label(error, systemImage: "exclamationmark.circle").font(FFont.body).foregroundStyle(Theme.warn)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            // The other ways in, plainly secondary.
            VStack(alignment: .leading, spacing: 18) {
                Rectangle().fill(Theme.ink.opacity(0.1)).frame(height: 1).accessibilityHidden(true)
                deviceLinkSection
                HStack(alignment: .center, spacing: 16) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("No account").jbs(14, .semibold).foregroundStyle(Theme.ink)
                        Text("Everything stays on this Mac and never syncs.").jbs(13).foregroundStyle(Theme.ink2)
                    }
                    Spacer(minLength: 12)
                    secondaryButton("Continue as Guest") { auth.signInAnonymously() }
                }
            }
            DisclosureGroup("Use your own server", isExpanded: $showsServer) { AccountServerSection().padding(.top, 12) }
                .jbs(14).foregroundStyle(Theme.ink2)
        }
        .frame(maxWidth: embedded ? .infinity : 520, alignment: .leading)
        .onChange(of: rowTarget, initial: true) { _, target in if target == "Server address" { showsServer = true } }
    }

    private var credentialActions: some View {
        Group {
            primaryButton("Sign In", systemImage: "arrow.right.to.line", action: signIn)
            secondaryButton("Create Account") {
                Task { await auth.signUpWithEmail(email, password) }
            }
        }
        .disabled(!credentialsReady)
    }

    private func signIn() {
        guard credentialsReady, !auth.isBusy else { return }
        Task { await auth.signInWithEmail(email, password) }
    }

    // MARK: Signed in

    @ViewBuilder
    private func signedInSection(email: String?, isAnonymous: Bool) -> some View {
        card {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    Text(accountInitials(email: email, isAnonymous: isAnonymous))
                        .font(FFont.section.weight(.semibold))
                        .foregroundStyle(isAnonymous ? Theme.ink2 : Theme.ok)
                        .frame(width: 48, height: 48)
                        .background((isAnonymous ? Theme.ink3 : Theme.ok).opacity(0.16), in: Circle())
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(email ?? "Guest").font(FFont.body.weight(.semibold)).foregroundStyle(Theme.ink)
                            .lineLimit(1).truncationMode(.middle)
                            .help(email ?? "Guest")
                        HStack(spacing: 6) {
                            Circle().fill(isAnonymous ? Theme.ink3 : Theme.ok)
                                .frame(width: 5, height: 5).accessibilityHidden(true)
                            Text(isAnonymous ? "Local guest profile" : "Connected · Nuvio")
                                .font(FFont.caption).foregroundStyle(Theme.ink2)
                        }
                    }
                    Spacer()
                }
                .modifier(SettingsRowHighlight(title: "Status"))

                if !isAnonymous {
                    Text("Restore profiles from account").font(FFont.body.weight(.semibold)).foregroundStyle(Theme.ink)
                    Text("Pull profiles, per-profile addons, debrid keys and playback preferences onto this Mac.")
                        .font(FFont.caption).foregroundStyle(Theme.ink2)

                    if restore.isRestoring {
                        VStack(alignment: .leading, spacing: 6) {
                            ProgressPill(fraction: restore.progress)
                            StatusLine(label: restore.statusText)
                        }
                    } else {
                        primaryButton("Restore profiles from account", systemImage: "arrow.down.circle") {
                            Task { await restore.restoreProfilesFromAccount() }
                        }
                    }

                    if let summary = restore.summary {
                        Text(summary.message)
                            .font(FFont.caption.weight(.semibold))
                            .foregroundStyle(Theme.ok)
                    }
                    if let error = restore.errorMessage {
                        Text(error).font(FFont.caption).foregroundStyle(Theme.warn)
                    }

                    secondaryButton("Push profiles to account") {
                        Task { await restore.pushProfilesToAccount() }
                    }
                } else {
                    Text("Guest mode keeps everything on this Mac. Sign out and use an account to sync across devices.")
                        .font(FFont.caption).foregroundStyle(Theme.ink2)
                }

                if ledgerPart == nil { signOutButton }
            }
        }

        AccountServerSection()

        if !isAnonymous {
            AccountPortalSection()
            if ledgerPart == nil { AccountDangerZoneSection() }
        }
    }

    private var signOutButton: some View {
        SettingsDangerButton(title: "Sign Out", confirmationTitle: "Click again to sign out") {
            Task { await auth.signOut() }
        }
        .disabled(auth.isBusy)
        .modifier(SettingsRowHighlight(title: "Sign Out"))
    }

    // MARK: Device link

    @ViewBuilder
    private var deviceLinkSection: some View {
        Group {
            VStack(alignment: .leading, spacing: 10) {
                Text("Link this Mac").jbs(14, .semibold).foregroundStyle(Theme.ink)
                Text("Get a code here and approve it at nuvio.tv/link. No password needed.")
                    .jbs(13).foregroundStyle(Theme.ink2)

                switch auth.deviceLink {
                case .idle:
                    secondaryButton("Get a code") { auth.startDeviceLink() }
                case .starting:
                    HStack(spacing: 8) {
                        FLoader()
                        Text("Starting…").font(FFont.caption).foregroundStyle(Theme.ink2)
                    }
                case .waiting(let code, let url, let completing):
                    VStack(alignment: .leading, spacing: 8) {
                        Text(code)
                            .font(FFont.page.weight(.bold))
                            .foregroundStyle(Theme.ink)
                        Text(url).font(FFont.caption).foregroundStyle(Theme.ink2)
                        if completing {
                            HStack(spacing: 8) {
                                FLoader()
                                Text("Completing sign in…").font(FFont.caption).foregroundStyle(Theme.ink2)
                            }
                        } else {
                            secondaryButton("Cancel") { auth.cancelDeviceLink() }
                        }
                    }
                case .failed(let reason):
                    VStack(alignment: .leading, spacing: 8) {
                        Text(reason).font(FFont.caption).foregroundStyle(Theme.warn)
                        secondaryButton("Retry") { auth.startDeviceLink() }
                    }
                }
            }
        }
    }

    private func accountInitials(email: String?, isAnonymous: Bool) -> String {
        guard !isAnonymous, let email, !email.isEmpty else { return "G" }
        let name = email.split(separator: "@").first.map(String.init) ?? email
        let parts = name.split(whereSeparator: { $0 == "." || $0 == "_" || $0 == "-" })
        return String(parts.prefix(2).compactMap(\.first)).uppercased()
    }
}
