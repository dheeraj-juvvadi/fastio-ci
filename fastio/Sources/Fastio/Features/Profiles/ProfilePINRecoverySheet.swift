import SwiftUI

struct ProfilePINRecoverySheet: View {
    let profile: Profile
    let recovered: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var message: String?
    @State private var request: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Recover profile PIN").font(FFont.page)
            Text("Enter your account password to remove the PIN for " + profile.name + ".")
                .font(FFont.body).foregroundStyle(Theme.ink2)
            SecureField("Account password", text: $password).textContentType(.password)
            if let message { Text(message).font(FFont.caption).foregroundStyle(Theme.ink2) }
            HStack {
                PillButton(title: "Cancel", height: 32) { dismiss() }
                Spacer()
                PillButton(title: request == nil ? "Remove PIN" : "Verifying…", height: 32, isOn: true) {
                    guard request == nil else { return }
                    let entered = password
                    password = ""
                    message = nil
                    request = Task { @MainActor in
                        defer { request = nil }
                        do {
                            try await ProfileChoice.recover(profile, password: entered)
                            guard !Task.isCancelled else { return }
                            dismiss()
                            recovered()
                        } catch {
                            guard !Task.isCancelled else { return }
                            message = (error as? ProfilePINRecovery.Failure)?.localizedDescription ?? "Couldn’t confirm the PIN change with your account."
                        }
                    }
                }
                .disabled(password.isEmpty || request != nil)
            }
        }
        .padding(24).frame(width: 400).background(Theme.canvas).foregroundStyle(Theme.ink)
        .onDisappear { password = ""; request?.cancel() }
    }
}
