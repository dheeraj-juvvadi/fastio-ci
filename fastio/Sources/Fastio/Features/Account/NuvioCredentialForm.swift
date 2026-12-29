// Nuvio Desktop 0.1.45-beta, GPL-3.0. SwiftUI adaptation by Fastio, 2026-12-26.
// See fastio/Notices/NuvioDesktop. AuthScreen.kt.
import SwiftUI

struct NuvioCredentialForm: View {
    let layout: NuvioAuthLayout
    let showLink: () -> Void
    @ObservedObject private var auth = AuthStore.shared
    @State private var email = ""
    @State private var password = ""
    @State private var visible = false
    @State private var registering = false
    @State private var submitted = false
    @State private var validation: String?
    @Environment(\.scenePhase) private var phase
    @Environment(\.colorSchemeContrast) private var contrast
    private enum Field { case email, password }
    @FocusState private var focused: Field?

    private var scale: CGFloat { layout.scale }
    private var dp: CGFloat { layout.dp }
    private var busy: Bool { submitted || auth.isBusy }
    private var canAct: Bool {
        !busy && !SnapshotHarness.isActive && !IsolatedRun.isActive && auth.state == .unauthenticated
    }
    private var muted: Color { contrast == .increased ? Theme.ink2 : Color(hex: "8B8F96") }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            heading
                .padding(.bottom, (layout.large ? 32 * scale : 28 * dp))
            input(.email)
            input(.password).padding(.top, 14 * dp)
            if let message = validation ?? auth.errorMessage {
                Text(message)
                    .font(NuvioDesktop.font(13 * scale)).foregroundStyle(Theme.error)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12 * dp)
                    .privacySensitive()
            }
            if registering { terms.padding(.top, 14 * scale) }
            submitButton.padding(.top, (layout.large ? 24 : 22) * scale)
            toggleMode.padding(.top, 18 * scale)
            separator.padding(.top, (layout.large ? 30 : 28) * scale)
            alternatives.padding(.top, (layout.large ? 26 : 24) * scale)
        }
        .disabled(busy)
        .onChange(of: email) { _, _ in clearError() }
        .onChange(of: password) { _, _ in clearError() }
        .onChange(of: phase) { _, next in if next != .active { visible = false } }
        .onDisappear { visible = false; password = "" }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 8 * dp) {
            Text(NuvioText.string(registering ? "Create Account" : "Welcome Back"))
                .font(NuvioDesktop.font((layout.large ? 30 : 28) * scale, .semibold))
                .tracking(-0.8 * scale)
                .accessibilityAddTraits(.isHeader)
            Text(NuvioText.string(registering ? "Sign up to sync your data across devices" :
                                 "Sign in to access your library and progress"))
                .font(NuvioDesktop.font(15 * scale)).foregroundStyle(Theme.ink3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func input(_ field: Field) -> some View {
        let isPassword = field == .password
        let title = NuvioText.string(isPassword ? "Password" : "Email")
        let shape = RoundedRectangle(cornerRadius: 14 * dp, style: .circular)
        let prompt = Text(title).foregroundColor(muted)
        return HStack(spacing: 12 * dp) {
            Image(systemName: isPassword ? "lock.fill" : "envelope.fill")
                .font(.system(size: 16 * scale)).foregroundStyle(muted)
                .frame(width: 20 * scale)
                .accessibilityHidden(true)
            Group {
                if isPassword && !visible {
                    SecureField(title, text: $password, prompt: prompt)
                        .textContentType(registering ? .newPassword : .password)
                } else if isPassword {
                    TextField(title, text: $password, prompt: prompt)
                        .textContentType(.password)
                } else {
                    TextField(title, text: $email, prompt: prompt)
                        .textContentType(.emailAddress)
                }
            }
            .textFieldStyle(.plain)
            .font(NuvioDesktop.font(16 * scale))
            .autocorrectionDisabled()
            .privacySensitive()
            .focused($focused, equals: field)
            .focusEffectDisabled()
            .accessibilityLabel(title)
            .submitLabel(isPassword ? .go : .next)
            .onSubmit {
                if isPassword { submit() } else { focused = .password }
            }
            if isPassword {
                Button {
                    visible.toggle()
                    focused = .password
                } label: {
                    Image(systemName: visible ? "eye.slash.fill" : "eye.fill")
                        .font(.system(size: 17 * scale))
                        .foregroundStyle(Theme.ink3)
                        .frame(width: 30 * dp, height: 36 * dp).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(visible ? "Hide password" : "Show password")
                .help(visible ? "Hide password" : "Show password")
            }
        }
        .padding(.horizontal, (layout.large ? 18 : 16) * scale)
        .frame(height: layout.fieldHeight)
        .background(Color.white.opacity(layout.large ? 0.04 : 0.035), in: shape)
        .overlay {
            shape.strokeBorder(focused == field ? Theme.focusRing :
                Color.white.opacity(contrast == .increased ? 0.38 : 0.08), lineWidth: 1.4 * dp)
                .allowsHitTesting(false)
        }
        .contentShape(shape)
        .onTapGesture { focused = field }
    }

    private var submitButton: some View {
        Button(action: submit) {
            if busy {
                ProgressView().controlSize(.small).tint(Theme.onSecondary)
                    .accessibilityLabel(registering ? "Creating account" : "Signing in")
            } else {
                Text(NuvioText.string(registering ? "Create Account" : "Sign In"))
                    .font(NuvioDesktop.font(16 * scale, .semibold))
            }
        }
        .buttonStyle(NuvioFormButtonStyle(height: layout.buttonHeight))
        .accessibilityIdentifier("gate-submit")
    }

    private var terms: some View {
        VStack(alignment: .leading, spacing: 4 * dp) {
            Text("By creating an account, you agree to the")
            if let url = URL(string: "https://nuvio.tv/terms") {
                Link("Nuvio Terms of Service", destination: url)
                    .foregroundStyle(Theme.ink)
                    .disabled(SnapshotHarness.isActive || IsolatedRun.isActive)
            }
        }
        .font(NuvioDesktop.font(13 * scale)).foregroundStyle(Theme.ink3)
    }

    private var toggleMode: some View {
        HStack(spacing: 6 * dp) {
            Text(NuvioText.string(registering ? "Already have an account?" : "Don't have an account?"))
                .foregroundStyle(Theme.ink3).font(NuvioDesktop.font(14 * scale))
            Button(NuvioText.string(registering ? "Sign In" : "Sign Up")) {
                visible = false
                registering.toggle()
                clearError()
                focused = email.isEmpty ? .email : .password
            }
            .buttonStyle(.plain).font(NuvioDesktop.font(14 * scale, .semibold))
            .fixedSize(horizontal: true, vertical: false)
        }
        .frame(maxWidth: .infinity)
    }

    private var separator: some View {
        HStack(spacing: 16 * dp) {
            Rectangle().fill(Color.white.opacity(0.10)).frame(height: dp)
            Text(NuvioText.string("or")).font(NuvioDesktop.font(13 * scale)).foregroundStyle(muted)
            Rectangle().fill(Color.white.opacity(0.10)).frame(height: dp)
        }
        .accessibilityHidden(true)
    }

    private var alternatives: some View {
        VStack(spacing: 14 * dp) {
            if !registering {
                Button(NuvioText.string("Sign In with Link")) {
                    guard canAct else { return }
                    focused = nil
                    visible = false
                    password = ""
                    clearError()
                    showLink()
                }
                .accessibilityIdentifier("gate-link")
            }
            Button(NuvioText.string("Continue Without Account")) {
                guard canAct else { return }
                focused = nil
                auth.cancelDeviceLink()
                auth.signInAnonymously()
            }
            .accessibilityIdentifier("gate-guest")
            Text(NuvioText.string("Your data will only be stored locally"))
                .font(NuvioDesktop.font(13 * scale)).foregroundStyle(muted)
                .multilineTextAlignment(.center)
        }
        .buttonStyle(NuvioFormButtonStyle(height: layout.buttonHeight, secondary: true))
        .font(NuvioDesktop.font(15 * scale))
    }

    private func clearError() {
        if validation != nil { validation = nil }
        if auth.errorMessage != nil { auth.errorMessage = nil }
    }

    private func submit() {
        guard canAct else { return }
        let address = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else {
            validation = "Enter your email address."
            focused = .email
            return
        }
        guard !password.isEmpty && (!registering || password.count >= 6) else {
            validation = registering ? "Use at least six characters for your password." : "Enter your password."
            focused = .password
            return
        }
        let creating = registering
        let secret = password
        clearError()
        focused = nil
        visible = false
        submitted = true
        auth.cancelDeviceLink()
        Task { @MainActor in
            defer { submitted = false }
            if creating { await auth.signUpWithEmail(address, secret) }
            else { await auth.signInWithEmail(address, secret) }
        }
    }
}
