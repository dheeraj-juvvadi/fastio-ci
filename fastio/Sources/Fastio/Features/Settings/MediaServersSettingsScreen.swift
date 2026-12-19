import SwiftUI

struct MediaServersSettingsScreen: View {
    var onBack: () -> Void
    @ObservedObject private var store = MediaServerStore.shared
    @State private var provider = MediaServerProvider.jellyfin
    @State private var address = ""
    @State private var username = ""
    @State private var secret = ""
    @State private var connecting = false
    @State private var error: String?
    @State private var connectTask: Task<Void, Never>?
    @State private var siloLogin: SiloSignIn?
    @State private var pairing: SiloClient.Pairing?
    @State private var siloProfileID = ""
    @State private var siloPIN = ""
    @State private var loginOwner: UUID?
    @ObservedObject private var settings = Settings.shared

    var body: some View {
        SettingsPageChrome(title: "Media Servers", onBack: onBack) {
            ForEach(store.connections) { connection in
                SettingsSection(title: connection.name) {
                    SettingsControlGroup {
                            Text(connection.provider.rawValue).font(FFont.caption.weight(.semibold)).foregroundStyle(Theme.ink2)
                            if connection.libraries.isEmpty { Text("No supported movie or series libraries were found.") }
                            ForEach(connection.libraries) { library in
                                SettingsPreferenceToggle(library.name, isOn: Binding(get: {
                                    store.connections.first { $0.id == connection.id }?.libraries.first { $0.id == library.id }?.selected ?? false
                                }, set: { store.setSelected($0, libraryID: library.id, connectionID: connection.id) }))
                            }
                            HStack {
                                PillButton(title: "Test connection", height: 32) { Task { await store.sync(connection.id, testOnly: true) } }
                                PillButton(title: "Sync now", height: 32) { Task { await store.sync(connection.id) } }
                                    .disabled(!connection.libraries.contains(where: \.selected))
                                Spacer()
                                if store.busy.contains(connection.id) { FLoader() }
                                SettingsDangerButton(title: "Remove", confirmationTitle: "Click again to remove") {
                                    store.remove(connection.id)
                                }
                            }.disabled(store.busy.contains(connection.id))
                            if let date = connection.lastSync {
                                Text("Last synced \(date.formatted())").font(FFont.caption).foregroundStyle(Theme.ink2)
                            }
                            if let message = store.errors[connection.id] {
                                Text(message).font(FFont.caption).foregroundStyle(Theme.lamp)
                                PillButton(title: "Retry", height: 32) { Task { await store.sync(connection.id) } }
                                    .disabled(store.busy.contains(connection.id))
                            }
                    }
                }
            }
            SettingsSection(title: store.connections.isEmpty ? "Connect a server" : "Connect another server") {
                SettingsControlGroup {
                        SettingsPreferencePicker("Provider", selection: $provider) {
                            ForEach(MediaServerProvider.allCases) { Text($0.rawValue).tag($0) }
                        }
                    if let session = siloLogin {
                        SettingsPreferencePicker("Silo profile", selection: $siloProfileID) {
                            ForEach(session.profiles) { profile in
                                Text(profile.locked ? "\(profile.name) · PIN" : profile.name).tag(profile.id)
                            }
                        }
                        if selectedSiloProfile?.locked == true {
                            SettingsPreferenceField("Profile PIN", text: $siloPIN, secure: true)
                        }
                        HStack {
                            PillButton(title: "Cancel", height: 32) { clearLogin() }
                            PillButton(title: "Connect profile", height: 32, action: confirmSilo)
                                .disabled(selectedSiloProfile == nil || (selectedSiloProfile?.locked == true && siloPIN.isEmpty))
                        }
                    } else if let pairing {
                        Text(pairing.userCode).font(.title.monospacedDigit()).textSelection(.enabled)
                        Link("Approve on " + (pairing.verification.host ?? "Silo"), destination: pairing.verification)
                        PillButton(title: "Cancel pairing", height: 32) { clearLogin() }
                    } else {
                        SettingsPreferenceField("Server address", text: $address)
                        if provider != .plex {
                            SettingsPreferenceField("Username", text: $username)
                        }
                        SettingsPreferenceField(provider == .plex ? "Plex access token" : "Password", text: $secret, secure: true)
                        Text("Credentials are stored in Keychain. Select libraries, then sync to browse them in Library.")
                            .font(FFont.caption).foregroundStyle(Theme.ink2)
                        HStack {
                            PillButton(title: error == nil ? "Connect and test" : "Retry connection", height: 32, action: connect)
                                .disabled(connecting || address.isEmpty || secret.isEmpty)
                            if provider == .silo {
                                PillButton(title: "Use a code", height: 32, action: pairSilo)
                                    .disabled(connecting || address.isEmpty)
                            }
                            if connecting { FLoader() }
                        }
                    }
                        if let error { Text(error).font(FFont.caption).foregroundStyle(Theme.lamp) }
                }
                .disabled(connecting)
            }
        }
        .onChange(of: provider) { _, _ in clearLogin(); username = ""; error = nil }
        .onChange(of: siloProfileID) { _, _ in siloPIN = "" }
        .onChange(of: settings.activeProfileID) { _, _ in clearLogin(); address = ""; username = ""; error = nil }
        .onDisappear { clearLogin() }
    }

    private var selectedSiloProfile: SiloProfile? { siloLogin?.profiles.first { $0.id == siloProfileID } }

    private func clearLogin() {
        connectTask?.cancel()
        if let code = pairing { Task { await SiloClient.cancel(code) } }
        pairing = nil
        if let session = siloLogin { Task { await SiloClient.abandon(session) } }
        siloLogin = nil; loginOwner = nil; secret = ""; siloPIN = ""; connecting = false
    }

    private func pairSilo() {
        guard let owner = settings.activeProfileID else { return }
        connecting = true
        error = nil
        let address = address
        connectTask = Task {
            defer { if !Task.isCancelled { connecting = false; pairing = nil } }
            do {
                let code = try await SiloClient.startCode(address: address)
                guard !Task.isCancelled, owner == settings.activeProfileID else {
                    Task { await SiloClient.cancel(code) }
                    return
                }
                pairing = code
                connecting = false
                let login = try await SiloClient.poll(code)
                guard !Task.isCancelled, owner == settings.activeProfileID else {
                    Task { await SiloClient.abandon(login) }
                    return
                }
                secret = ""
                loginOwner = owner
                siloProfileID = login.profiles.first?.id ?? ""
                siloLogin = login
            } catch {
                guard !Task.isCancelled else { return }
                self.error = (error as? SourceServiceError)?.errorDescription ?? "Silo could not complete device pairing."
            }
        }
    }

    private func confirmSilo() {
        guard let session = siloLogin, let selected = selectedSiloProfile, let owner = loginOwner else { return }
        let pin = siloPIN
        connecting = true
        error = nil
        connectTask = Task {
            defer { if !Task.isCancelled { connecting = false } }
            do {
                let (connection, token) = try await SiloClient.finish(session, profile: selected, pin: pin)
                try Task.checkCancellation()
                guard owner == settings.activeProfileID else { throw CancellationError() }
                try store.saveConnection(connection, token: token, expectedProfile: owner)
                siloLogin = nil; loginOwner = nil; siloPIN = ""; address = ""; username = ""
            } catch {
                guard !Task.isCancelled else { return }
                self.error = (error as? SourceServiceError)?.errorDescription ?? "Could not connect this Silo profile."
            }
        }
    }

    private func connect() {
        connecting = true; error = nil
        let selectedProvider = provider, selectedAddress = address, user = username, credential = secret
        let owner = settings.activeProfileID
        connectTask = Task {
            defer { if !Task.isCancelled { connecting = false } }
            do {
                if selectedProvider == .silo {
                    guard let owner else { throw SourceServiceError.unsupported("Select a Fastio profile first.") }
                    let login = try await SiloClient.login(address: selectedAddress, username: user, password: credential)
                    guard !Task.isCancelled, owner == settings.activeProfileID else {
                        Task { await SiloClient.abandon(login) }
                        throw CancellationError()
                    }
                    secret = ""
                    loginOwner = owner
                    siloProfileID = login.profiles.first?.id ?? ""
                    siloLogin = login
                    return
                }
                try await store.connect(provider: selectedProvider, address: selectedAddress, username: user, secret: credential)
                secret = ""; address = ""; username = ""
            } catch {
                guard !Task.isCancelled else { return }
                self.error = LogRedaction.redact((error as? SourceServiceError)?.errorDescription ?? "Connection failed. Check the server and retry.")
            }
        }
    }
}
