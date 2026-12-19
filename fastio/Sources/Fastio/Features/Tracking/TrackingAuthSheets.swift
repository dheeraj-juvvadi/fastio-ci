import SwiftUI
import AppKit

// MARK: - Auth sheets
//
// The source launches the system browser and completes the flow from a deep
// link (`nuvio://auth/trakt`, `nuvio://auth/simkl`). A SwiftUI app can register
// the scheme in Info.plist, but the frozen bundle plist cannot be edited here,
// so the callback is pasted back in — the same completion step
// (`completeAuthorizationFromCallback`) with the URL as input.

private func openInBrowser(_ url: URL) {
    guard !SnapshotHarness.isActive else { return }
    NSWorkspace.shared.open(url)
}

struct TraktAuthSheet: View {
    var snapshotCallback: String? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var callback = ""
    @State private var error: String?
    @State private var working = false
    @FocusState private var callbackFocused: Bool

    private var isPreview: Bool { SnapshotHarness.isActive || snapshotCallback != nil }

    private func close() {
        if !isPreview { TraktClient.shared.cancelAuthorization() }
        dismiss()
    }

    var body: some View {
        AuthSheetChrome(
            title: "Connect Trakt",
            subtitle: "Authorize fastio in your browser, then paste the callback URL back here.",
            onClose: close
        ) {
            VStack(alignment: .leading, spacing: 12) {
                PillButton(title: "Open Trakt authorization page", icon: "arrow.up.right") {
                    guard !isPreview else { return }
                    do {
                        let url = try TraktClient.shared.authorizationURL()
                        openInBrowser(url)
                    } catch {
                        self.error = error.localizedDescription
                    }
                }

                Text("The browser ends on \(TraktClient.redirectURI)?code=…&state=… — copy the whole address.")
                    .font(FFont.caption)
                    .foregroundStyle(Theme.ink3)
                    .fixedSize(horizontal: false, vertical: true)

                TextField("nuvio://auth/trakt?code=…", text: $callback)
                    .textFieldStyle(.plain)
                    .font(FFont.body)
                    .padding(.horizontal, 16)
                    .frame(height: 44)
                    .fGlass(Capsule(), style: .flat)
                    .focused($callbackFocused)
                    .fFocusRing(Capsule(), isFocused: callbackFocused)
                    .accessibilityLabel("Trakt browser callback address")

                if let error {
                    Text(error)
                        .font(FFont.caption)
                        .foregroundStyle(Theme.warn)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } footer: {
            HStack {
                PillButton(title: "Cancel", action: close)
                Spacer()
                if working { FLoader().accessibilityLabel("Connecting Trakt") }
                PillButton(title: working ? "Connecting…" : "Connect", isOn: true) {
                    guard !isPreview else { return }
                    working = true
                    error = nil
                    Task {
                        do {
                            try await TraktClient.shared.completeAuthorization(callback: callback)
                            await MainActor.run { dismiss() }
                        } catch {
                            await MainActor.run {
                                self.error = error.localizedDescription
                                working = false
                            }
                        }
                    }
                }
                .disabled(working || callback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .task { if let snapshotCallback { callback = snapshotCallback } }
    }
}

struct SimklAuthSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var settings = Settings.shared
    @State private var pin: SimklClient.PairingCode?
    @State private var pairingTask: Task<Void, Never>?
    @State private var callbackMode = false
    @State private var callback = ""
    @State private var error: String?
    @State private var working = false
    @FocusState private var callbackFocused: Bool

    private func close() {
        pairingTask?.cancel()
        if callbackMode && !SnapshotHarness.isActive { SimklClient.shared.cancelAuthorization() }
        dismiss()
    }

    var body: some View {
        AuthSheetChrome(
            title: "Connect Simkl",
            subtitle: callbackMode ? "Authorize in your browser, then paste the callback address." : "Pair this profile with your Simkl account.",
            onClose: close
        ) {
            VStack(alignment: .leading, spacing: 12) {
                if !callbackMode {
                    if let pin {
                        Text(pin.code)
                            .font(FFont.page)
                            .textSelection(.enabled)
                            .accessibilityLabel("Pairing code \(pin.code)")
                        PillButton(title: "Enter code on Simkl", icon: "arrow.up.right") { openInBrowser(pin.page) }
                        StatusLine(label: "Waiting for authorization", active: working)
                    } else {
                        PillButton(title: working ? "Requesting code…" : "Get pairing code", isOn: true) {
                            beginPairing()
                        }.disabled(working)
                        Button("Use a browser callback instead") {
                            callbackMode = true
                            error = nil
                        }.disabled(working)
                    }
                } else {
                    PillButton(title: "Open Simkl authorization page", icon: "arrow.up.right") {
                        guard !SnapshotHarness.isActive else { return }
                        do {
                            let url = try SimklClient.shared.authorizationURL()
                            openInBrowser(url)
                        } catch {
                            self.error = error.localizedDescription
                        }
                    }

                    Text("The browser ends on \(SimklClient.redirectURI)?code=…&state=… — copy the whole address.")
                        .font(FFont.caption)
                        .foregroundStyle(Theme.ink3)
                        .fixedSize(horizontal: false, vertical: true)

                    TextField("nuvio://auth/simkl?code=…", text: $callback)
                        .textFieldStyle(.plain)
                        .font(FFont.body)
                        .padding(.horizontal, 16)
                        .frame(height: 44)
                        .fGlass(Capsule(), style: .flat)
                        .focused($callbackFocused)
                        .fFocusRing(Capsule(), isFocused: callbackFocused)
                        .accessibilityLabel("Simkl browser callback address")

                }
                if let error {
                    Text(error)
                        .font(FFont.caption)
                        .foregroundStyle(Theme.warn)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } footer: {
            HStack {
                PillButton(title: "Cancel", action: close)
                Spacer()
                if working { FLoader().accessibilityLabel("Connecting Simkl") }
                if callbackMode {
                    PillButton(title: working ? "Connecting…" : "Connect", isOn: true) {
                        guard !SnapshotHarness.isActive else { return }
                        working = true
                        error = nil
                        pairingTask = Task { @MainActor in
                            do {
                                try await SimklClient.shared.completeAuthorization(callback: callback)
                                try Task.checkCancellation()
                                dismiss()
                            } catch {
                                await MainActor.run {
                                    self.error = error.localizedDescription
                                    working = false
                                }
                            }
                        }
                    }
                    .disabled(working || callback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .onDisappear { pairingTask?.cancel() }
        .onChange(of: settings.activeProfileID) { _, _ in
            pairingTask?.cancel()
            dismiss()
        }
    }

    private func beginPairing() {
        guard !SnapshotHarness.isActive, !working else { return }
        error = nil
        working = true
        pairingTask = Task { @MainActor in
            defer { working = false }
            do {
                try await SimklClient.shared.pair { pin = $0 }
                try Task.checkCancellation()
                TrackingSyncService.shared.syncNow()
                dismiss()
            } catch is CancellationError {
                return
            } catch {
                pin = nil
                self.error = error.localizedDescription
            }
        }
    }
}

struct MdbListAuthSheet: View {
    @Environment(\.dismiss) private var dismiss
    // Access credentials only after an action passes the snapshot guard.
    private var client: MdbListClient { MdbListClient.shared }

    @State private var apiKey = ""
    @State private var session: MdbListDeviceSession?
    @State private var error: String?
    @State private var pollTask: Task<Void, Never>?
    @FocusState private var apiKeyFocused: Bool

    private func close() {
        if !SnapshotHarness.isActive { client.cancelDeviceAuthorization() }
        pollTask?.cancel()
        dismiss()
    }

    var body: some View {
        AuthSheetChrome(
            title: "Connect MDBList",
            subtitle: "Use a device code, or paste an API key from your MDBList account.",
            onClose: close
        ) {
            VStack(alignment: .leading, spacing: 16) {
                if let session {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Enter this code on mdblist.com")
                            .font(FFont.body)
                            .foregroundStyle(Theme.ink2)
                        Text(session.userCode)
                            .font(FFont.page)
                            .foregroundStyle(Theme.ink)
                            .textSelection(.enabled)
                        PillButton(title: "Open verification page", icon: "arrow.up.right") {
                            if let url = URL(string: session.verificationURLComplete) {
                                openInBrowser(url)
                            }
                        }
                        StatusLine(label: "Waiting for authorization", active: !SnapshotHarness.isActive)
                    }
                } else {
                    PillButton(title: "Start device authorization") {
                        startDeviceFlow()
                    }
                }

                Text("Or use an API key.")
                    .font(FFont.caption).foregroundStyle(Theme.ink3)

                VStack(alignment: .leading, spacing: 8) {
                    Text("API key")
                        .font(FFont.body)
                        .foregroundStyle(Theme.ink2)
                    SecureField("MDBList API key", text: $apiKey)
                        .textFieldStyle(.plain)
                        .font(FFont.body)
                        .padding(.horizontal, 16)
                        .frame(height: 44)
                        .fGlass(Capsule(), style: .flat)
                        .focused($apiKeyFocused)
                        .fFocusRing(Capsule(), isFocused: apiKeyFocused)
                        .accessibilityLabel("MDBList API key")
                }

                if let error {
                    Text(error)
                        .font(FFont.caption)
                        .foregroundStyle(Theme.warn)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } footer: {
            HStack {
                PillButton(title: "Cancel", action: close)
                Spacer()
                PillButton(title: "Save API key", isOn: true) {
                    guard !SnapshotHarness.isActive else { return }
                    client.setAPIKey(apiKey)
                    Task {
                        _ = try? await client.refreshUser()
                        await MainActor.run { dismiss() }
                    }
                }
                .disabled(apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .onDisappear { pollTask?.cancel() }
    }

    private func startDeviceFlow() {
        guard !SnapshotHarness.isActive else { return }
        error = nil
        Task {
            do {
                let started = try await client.startDeviceAuthorization()
                await MainActor.run { session = started }
                pollTask?.cancel()
                pollTask = Task {
                    while !Task.isCancelled && !SnapshotHarness.isActive {
                        try? await Task.sleep(nanoseconds: UInt64(started.intervalSeconds) * 1_000_000_000)
                        do {
                            let result = try await client.pollDeviceAuthorization()
                            switch result {
                            case .authorized:
                                _ = try? await client.refreshUser()
                                await MainActor.run { dismiss() }
                                return
                            case .denied:
                                await MainActor.run { error = "Authorization denied." }
                                return
                            case .expired:
                                await MainActor.run { error = "Code expired. Start again." }
                                return
                            case .pending:
                                continue
                            }
                        } catch {
                            await MainActor.run { self.error = error.localizedDescription }
                            return
                        }
                    }
                }
            } catch {
                await MainActor.run { self.error = error.localizedDescription }
            }
        }
    }
}

// MARK: - Shared sheet chrome

struct AuthSheetChrome<Content: View, Footer: View>: View {
    let title: String
    let subtitle: String
    var onClose: (() -> Void)? = nil
    @ViewBuilder var content: () -> Content
    @ViewBuilder var footer: () -> Footer
    @Environment(\.dismiss) private var dismiss

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    Text(title.asTitle)
                        .jbs(28, .bold)
                        .foregroundStyle(Theme.ink)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    Droplet(icon: "xmark", size: 32, accessibilityTitle: "Close authorization", action: close)
                }
                Text(subtitle)
                    .font(FFont.body)
                    .foregroundStyle(Theme.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ViewThatFits(in: .vertical) {
                content().frame(maxWidth: .infinity, alignment: .leading).padding(4)
                ScrollView { content().frame(maxWidth: .infinity, alignment: .leading).padding(4) }
            }
            footer()
        }
        .padding(24)
        .frame(minWidth: 420, idealWidth: 500, maxWidth: 560, maxHeight: 620, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .presentationBackground(.clear)
        .preferredColorScheme(.dark)
        .artContext(false)
        .tint(Theme.ink)
        .onExitCommand(perform: close)
    }
}
