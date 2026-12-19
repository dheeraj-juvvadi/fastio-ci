import SwiftUI

// MARK: - Backend server picker
//
// The account page owns where this Mac talks to: the official hosted backend
// (resolved from `.well-known/nuvio`) or a self-hosted Nuvio v1 backend. The
// chosen server is persisted by BackendConfiguration and used by AuthStore,
// profile restore and every PostgREST/RPC call.

struct AccountServerSection: View {
    @State private var config: BackendServerConfiguration?
    @State private var draft = ""
    @State private var isBusy = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    var body: some View {
        card {
            VStack(alignment: .leading, spacing: 12) {
                Text("Backend server")
                    .font(FFont.body.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                Text("Sign in, profile sync and restore all use this server. Only self-hosted servers that advertise a Nuvio v1 discovery document can be connected.")
                    .font(FFont.caption)
                    .foregroundStyle(Theme.ink2)

                HStack(spacing: 8) {
                    Text(config?.isCustom == true ? "Custom" : "Official")
                        .font(FFont.caption.weight(.semibold))
                        .foregroundStyle(config?.isCustom == true ? Theme.ink : Theme.ink3)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Theme.fill))
                    Text(config?.normalizedBackendURL ?? "…")
                        .font(FFont.caption)
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Server address")
                        .font(FFont.caption.weight(.semibold))
                        .foregroundStyle(Theme.ink3)
                    TextField("https://my-nuvio.example", text: $draft)
                        .textFieldStyle(.plain)
                        .font(FFont.body)
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .fGlass(Capsule(), style: .flat)
                        .accessibilityLabel("Server address")
                        .modifier(SettingsRowHighlight(title: "Server address"))
                        .onSubmit { connect() }
                }

                HStack(spacing: 10) {
                    button("Connect", filled: true, enabled: !draft.trimmingCharacters(in: .whitespaces).isEmpty && !isBusy) {
                        connect()
                    }
                    button("Reset to official", filled: false, enabled: !isBusy) {
                        reset()
                    }
                    if isBusy {
                        FLoader()
                    }
                }

                if let statusMessage {
                    Text(statusMessage)
                        .font(FFont.caption)
                        .foregroundStyle(Theme.ok)
                }
                if let errorMessage {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(errorMessage)
                            .font(FFont.caption)
                            .foregroundStyle(Theme.warn)
                        Button("Retry") {
                            if draft.trimmingCharacters(in: .whitespaces).isEmpty { reset() } else { connect() }
                        }
                        .buttonStyle(.glass)
                        .font(FFont.caption.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                    }
                }
            }
        }
        .task { await load() }
    }

    private func load() async {
        config = await SupabaseClient.shared.configuration()
        if config?.isCustom == true {
            draft = config?.normalizedBackendURL ?? ""
        }
    }

    private func connect() {
        let address = draft
        isBusy = true
        statusMessage = nil
        errorMessage = nil
        Task {
            do {
                let applied = try await BackendConfiguration.shared.connectCustomServer(address)
                config = applied
                draft = applied.normalizedBackendURL
                statusMessage = "Connected. Sign in again to use this server."
                await AuthStore.shared.signOut()
            } catch {
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
            isBusy = false
        }
    }

    private func reset() {
        isBusy = true
        statusMessage = nil
        errorMessage = nil
        Task {
            config = await BackendConfiguration.shared.resetToOfficial()
            draft = ""
            statusMessage = "Using the official server."
            isBusy = false
        }
    }

    private func button(_ title: String, filled: Bool, enabled: Bool, action: @escaping () -> Void) -> some View {
        PillButton(title: title, height: 32, isOn: filled, action: action)
            .disabled(!enabled)
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fGlass(RoundedRectangle(cornerRadius: 18, style: .continuous), style: .flat)
    }
}
