import AppKit
import SwiftUI

// MARK: - Plan / portal + account deletion
//
// Upstream's AccountSettingsPage has plan status and a management portal link;
// ours has no billing backend, so the portal opens the web account page. The
// danger zone implements the required confirmation flow: the destructive
// action stays disabled until the user types DELETE, and a failed delete
// leaves the account untouched and offers Retry.

struct AccountPortalSection: View {
    var body: some View {
        card {
            VStack(alignment: .leading, spacing: 10) {
                Text("Plan & subscription")
                    .font(FFont.body.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                Text("Nuvio plans, invoices and cancellation are handled in the web account portal.")
                    .font(FFont.caption)
                    .foregroundStyle(Theme.ink2)
                PillButton(title: "Manage", icon: "arrow.up.right", height: 32,
                           accessibilityTitle: "Open account portal") {
                    if let url = URL(string: "https://nuvio.tv/account") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fGlass(RoundedRectangle(cornerRadius: 18, style: .continuous), style: .flat)
    }
}

struct AccountDangerZoneSection: View {
    @ObservedObject private var auth = AuthStore.shared
    @State private var isConfirming = false
    @State private var confirmation = ""
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var didDelete = false

    private var canDelete: Bool {
        confirmation.trimmingCharacters(in: .whitespaces).uppercased() == "DELETE" && !isWorking
    }

    var body: some View {
        card {
            VStack(alignment: .leading, spacing: 12) {
                Text("Delete account")
                    .font(FFont.body.weight(.semibold))
                    .foregroundStyle(Theme.warn)
                Text("Permanently deletes the account on this server and removes its synced profiles, addons and watch history from this Mac. Local guest data is not affected.")
                    .font(FFont.caption)
                    .foregroundStyle(Theme.ink2)

                if didDelete {
                    Text("Account deleted")
                        .font(FFont.caption.weight(.semibold))
                        .foregroundStyle(Theme.ok)
                } else if !isConfirming {
                    SettingsDangerButton(title: "Delete account…", confirmationTitle: "Continue to confirmation") {
                        isConfirming = true
                    }
                    .disabled(isWorking)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Type DELETE to confirm.")
                            .font(FFont.caption)
                            .foregroundStyle(Theme.ink3)
                        TextField("DELETE", text: $confirmation)
                            .textFieldStyle(.plain)
                            .font(FFont.body.weight(.semibold))
                            .foregroundStyle(Theme.ink)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .fGlass(Capsule(), style: .flat)
                            .accessibilityLabel("Type DELETE to confirm")
                        HStack(spacing: 10) {
                            SettingsDangerButton(title: "Delete forever") { performDelete() }
                                .disabled(!canDelete)
                            PillButton(title: "Cancel", height: 32) {
                                isConfirming = false
                                confirmation = ""
                                errorMessage = nil
                            }
                            if isWorking {
                                FLoader()
                            }
                        }
                    }
                }

                if let errorMessage {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(errorMessage)
                            .font(FFont.caption)
                            .foregroundStyle(Theme.warn)
                        SettingsDangerButton(title: "Retry", confirmationTitle: "Retry deleting account") { performDelete() }
                            .disabled(!canDelete)
                    }
                }
            }
        }
    }

    private func performDelete() {
        isWorking = true
        errorMessage = nil
        Task {
            do {
                try await auth.deleteAccount()
                didDelete = true
                isConfirming = false
                confirmation = ""
            } catch {
                errorMessage = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
            }
            isWorking = false
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fGlass(RoundedRectangle(cornerRadius: 18, style: .continuous), style: .flat)
            .modifier(SettingsRowHighlight(title: "Delete account"))
    }
}
