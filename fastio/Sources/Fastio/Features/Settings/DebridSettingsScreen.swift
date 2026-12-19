import SwiftUI

// MARK: - Connected Services / Debrid
// (source settings/DebridSettingsPage.kt)
//
// Source section order: CONNECTED SERVICES (enable + resolver preference),
// ACCOUNTS (one row per provider with connected/not-set status), then LINK
// PREPARATION and RESULT MANAGEMENT once a resolver exists.
//
// Provider rows open an API-key sheet; TorBox validates against the real API
// through `TorBoxClient.validateCredentials()`, so feedback is a live account
// check rather than a format guess.

struct DebridSettingsScreen: View {
    let onBack: () -> Void
    /// Only the debrid slice is observed; edits still write through `Settings`
    /// so the profile document stays the source of truth (audit A1).
    @Environment(\.settingsLedger) private var ledger
    @ObservedObject private var debridStore = DebridStore.shared
    private let settings = Settings.shared

    @State private var editingProvider: DebridSettings.Provider?
    @State private var keyDraft = ""
    @State private var validation: ValidationState = .idle
    @State private var account: DebridAccount?
    @State private var showCloudLibrary = false
    @State private var validationTask: Task<Void, Never>?

    enum ValidationState: Equatable {
        case idle
        case checking
        case success(String)
        case failure(String)
    }

    var body: some View {
        SettingsPageChrome(title: "Connected Services", onBack: onBack) {
            accountsSection
            serviceSection
            if settings.debrid.enabled && settings.debrid.hasCredentials {
                preparationSection
                resultManagementSection
            } else if ledger == nil {
                SettingsSection(title: "Accounts") {
                    SettingsGroup {
                        SettingsInfoRow(
                            text: "Add a provider API key to resolve playable links and enable instant playback.",
                            symbol: "key.fill"
                        )
                    }
                }
            }
        }
        .sheet(item: $editingProvider) { provider in
            apiKeySheet(provider)
        }
        .sheet(isPresented: $showCloudLibrary) { DebridCloudScreen() }
        .onChange(of: editingProvider) { _, _ in
            validationTask?.cancel()
            validation = .idle
        }
        .onDisappear { validationTask?.cancel() }
        .onChange(of: settings.activeProfileID) { _, _ in account = nil }
    }

    // MARK: CONNECTED SERVICES

    private var serviceSection: some View {
        SettingsSection(title: ledger == nil ? "Connected Services" : "") {
            SettingsGroup {
                if ledger == nil {
                    SettingsInfoRow(
                        text: "TorBox links are requested on demand and persisted for at most 2h 15m. API requests share a 240/min budget; download links are limited to 20/min, new torrents to 60/hour. Throttling pauses requests; seeking never mints a new link."
                    )
                }
                SettingsSwitchRow(
                    title: "Cloud library",
                    subtitle: "Browse files from connected cloud accounts in Library.",
                    isOn: Binding(
                        get: { settings.debrid.cloudLibraryEnabled },
                        set: { settings.debrid.cloudLibraryEnabled = $0 }
                    ),
                    enabled: !debridStore.settings.cloudProviders.isEmpty
                )
                if settings.debrid.cloudLibraryEnabled && !debridStore.settings.cloudProviders.isEmpty {
                    SettingsNavigationRow(title: "Browse cloud library", action: { showCloudLibrary = true })
                }
                SettingsSwitchRow(
                    title: "Resolve playable links",
                    subtitle: "Use the connected provider to turn torrents into direct links.",
                    isOn: Binding(
                        get: { settings.debrid.enabled },
                        set: { settings.debrid.enabled = $0 }
                    ),
                    enabled: !settings.debrid.connectedProviders.isEmpty
                )
                if settings.debrid.enabled && settings.debrid.connectedProviders.count > 1 {
                    SettingsStaticRow(
                        title: "Resolve with",
                        subtitle: "Preferred provider when several are connected.",
                        trailing: {
                            Picker("", selection: Binding(
                                get: { settings.debrid.providerID },
                                set: { settings.debrid.providerID = $0 }
                            )) {
                                ForEach(settings.debrid.connectedProviders, id: \.self) { id in
                                    Text(displayName(for: id)).tag(id)
                                }
                            }
                            .labelsHidden().pickerStyle(.menu).buttonStyle(.plain)
                            .frame(width: 150)
                            .font(FFont.caption.weight(.semibold))
                            .padding(.horizontal, 12).frame(minHeight: 32)
                            .fGlass(Capsule(), style: .flat)
                            .accessibilityLabel("Resolve with")
                        }
                    )
                }
                SettingsSwitchRow(
                    title: "Prefer cached streams",
                    subtitle: "Show instantly playable results first.",
                    isOn: Binding(
                        get: { debridStore.settings.useCachedStreams },
                        set: { settings.debrid.useCachedStreams = $0 }
                    ),
                    enabled: ledger != nil || settings.debrid.hasCredentials
                )
            }
        }
    }

    // MARK: ACCOUNTS

    private var accountsSection: some View {
        SettingsSection(title: ledger == nil ? "Debrid account" : "Accounts") {
            SettingsGroup {
                ForEach(DebridSettings.providers.filter { LibraryCloudProvider(rawValue: $0.id) != nil }) { provider in
                    if ledger != nil { ledgerProviderRow(provider) }
                    else { providerRow(provider) }
                }
            }
        }
    }

    private func providerRow(_ provider: DebridSettings.Provider) -> some View {
        let key = settings.debrid.apiKey(for: provider.id)
        let connected = !key.isEmpty
        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                Text(provider.id == "torbox" ? "TB" : "P").font(FFont.body.weight(.bold)).foregroundStyle(Theme.ok)
                    .frame(width: 48, height: 48).background(Theme.ok.opacity(0.12), in: Circle())
                VStack(alignment: .leading, spacing: 4) {
                    Text(provider.displayName).font(FFont.body.weight(.semibold))
                    HStack(spacing: 6) {
                        Circle().fill(connected ? Theme.ok : Theme.ink3).frame(width: 5, height: 5)
                        Text(connected ? (provider.id == "premiumize" ? "Connected · Cloud files" : "Configured · \(account?.planName ?? "Manage to view plan")") : "Not connected")
                            .font(FFont.caption).foregroundStyle(Theme.ink2)
                    }
                    if connected {
                        Text(maskedKey(key, provider: provider.id))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Theme.ink2)
                    }
                    if provider.id == "torbox", let expiry = account?.premiumExpiresAt {
                        Text("Expires \(expiry.formatted(date: .abbreviated, time: .omitted))")
                            .font(FFont.caption).foregroundStyle(Theme.ink3)
                    }
                }
                Spacer(minLength: 0)
                PillButton(title: "Manage", height: 32) {
                    keyDraft = key
                    validation = .idle
                    editingProvider = provider
                }
            }
            if provider.id == "torbox", let bytes = account?.downloadedBytes {
                Text("Total downloaded · \(DownloadFormat.bytes(bytes))")
                    .font(FFont.caption).foregroundStyle(Theme.ink2)
                Text("The account endpoint supplies total usage, not a monthly quota.")
                    .font(FFont.caption).foregroundStyle(Theme.ink3)
            } else if connected && provider.id == "torbox" {
                Text("Plan, expiry and usage appear after validating your account with Manage.")
                    .font(FFont.caption).foregroundStyle(Theme.ink3)
            }
            if connected {
                SettingsDangerButton(title: "Disconnect", confirmationTitle: "Click again to disconnect") { disconnect(provider) }
            }
        }
        .padding(20)
        .modifier(SettingsRowHighlight(title: provider.displayName))
    }

    private func ledgerProviderRow(_ provider: DebridSettings.Provider) -> some View {
        let key = settings.debrid.apiKey(for: provider.id)
        let isTorBox = provider.id == "torbox"
        let fact = key.isEmpty ? "Not connected" : [
            maskedKey(key, provider: provider.id),
            isTorBox ? account?.planName : nil,
            isTorBox ? account?.premiumExpiresAt.map { "Expires " + $0.formatted(date: .abbreviated, time: .omitted) } : nil,
            isTorBox ? account?.downloadedBytes.map { DownloadFormat.bytes($0) + " downloaded" } : nil
        ].compactMap { $0 }.joined(separator: " · ")
        return SettingsStaticRow(title: provider.displayName, subtitle: fact) {
            Button(key.isEmpty ? "Connect" : "Manage") {
                keyDraft = key
                validation = .idle
                editingProvider = provider
            }
            if !key.isEmpty {
                SettingsDangerButton(title: "Disconnect", confirmationTitle: "Click again to disconnect") { disconnect(provider) }
            }
        }
    }

    private func maskedKey(_ key: String, provider: String) -> String {
        guard key.count > 8 else { return "••••" }
        return (provider == "torbox" && key.hasPrefix("tb_") ? "tb_" : "") + "••••" + key.suffix(4)
    }

    // MARK: LINK PREPARATION

    private var preparationSection: some View {
        SettingsSection(title: "Link preparation") {
            SettingsGroup {
                SettingsSwitchRow(
                    title: "Prepare instant playback",
                    subtitle: "Prepares the hovered stream's link once per title. Respects TorBox limits.",
                    isOn: Binding(
                        get: { settings.debrid.instantPlaybackLimit > 0 },
                        set: { settings.debrid.instantPlaybackLimit = $0 ? 1 : 0 }
                    )
                )
            }
        }
    }

    // MARK: RESULT MANAGEMENT

    private var resultManagementSection: some View {
        SettingsSection(title: "Result management") {
            SettingsGroup {
                SettingsSliderRow(
                    title: "Max results",
                    value: Binding(
                        get: { Double(settings.debrid.maxResults) },
                        set: { settings.debrid.maxResults = Int($0) }
                    ),
                    range: 5...50,
                    step: 5,
                    enabled: true
                ) { "\(Int($0))" }
            }
        }
    }

    // MARK: API key sheet

    private func apiKeySheet(_ provider: DebridSettings.Provider) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(provider.displayName).font(FFont.page).foregroundStyle(Theme.ink)
                    Text("Paste the API key from your \(provider.displayName) account.")
                        .font(FFont.caption).foregroundStyle(Theme.ink2)
                }
                Spacer()
                Droplet(icon: "xmark", size: 32, accessibilityTitle: "Close provider settings") { editingProvider = nil }
            }

            SettingsPreferenceField("API key", text: $keyDraft, secure: true)

            switch validation {
            case .idle:
                EmptyView()
            case .checking:
                HStack(spacing: 8) {
                    FLoader()
                    Text("Checking with \(provider.displayName)…")
                        .font(FFont.caption)
                        .foregroundStyle(Theme.ink2)
                }
            case .success(let message):
                Label(message, systemImage: "checkmark.circle.fill")
                    .font(FFont.caption)
                    .foregroundStyle(Theme.ok)
            case .failure(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(FFont.caption)
                    .foregroundStyle(Theme.lamp)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if !settings.debrid.apiKey(for: provider.id).isEmpty {
                    SettingsDangerButton(title: "Disconnect", confirmationTitle: "Click again to disconnect") {
                        disconnect(provider)
                        editingProvider = nil
                    }
                }
                Spacer()
                PillButton(title: "Cancel", height: 32) { editingProvider = nil }
                PillButton(title: "Save", height: 32, isOn: true) { save(provider) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(validation == .checking || keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 440)
        .background(Theme.canvas, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .artContext(false)
        .onExitCommand { editingProvider = nil }
        .preferredColorScheme(.dark)
    }

    private func save(_ provider: DebridSettings.Provider) {
        let key = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, let cloudProvider = LibraryCloudProvider(rawValue: provider.id) else { return }
        let profileID = settings.activeProfileID

        validation = .checking
        validationTask?.cancel()
        validationTask = Task { @MainActor in
            do {
                let torboxAccount: DebridAccount?
                if cloudProvider == .torbox {
                    torboxAccount = try await TorBoxClient(apiKey: key).validateCredentials()
                } else {
                    try await CloudLibraryClient().validatePremiumize(key: key)
                    torboxAccount = nil
                }
                guard !Task.isCancelled, settings.activeProfileID == profileID,
                      editingProvider?.id == provider.id else { return }
                var debrid = settings.debrid
                debrid.setAPIKey(key, for: provider.id)
                if cloudProvider == .torbox {
                    debrid.providerID = provider.id
                    debrid.enabled = true
                }
                settings.debrid = debrid
                if let torboxAccount {
                    self.account = torboxAccount
                    IntegrationsDebridDiagnostics.shared.validated(torboxAccount,
                        scope: CloudLibraryScope(profile: profileID, settings: debrid))
                }
                let plan = torboxAccount?.planName ?? provider.displayName
                validation = .success("Connected to \(plan)")
            } catch {
                guard !Task.isCancelled, settings.activeProfileID == profileID else { return }
                validation = .failure("Connection check failed. Check the key and connection; if throttled, wait before retrying. Existing credentials were not changed.")
            }
        }
    }

    private func displayName(for id: String) -> String {
        DebridSettings.providers.first { $0.id == id }?.displayName ?? id.capitalized
    }

    private func disconnect(_ provider: DebridSettings.Provider) {
        var debrid = settings.debrid
        debrid.setAPIKey("", for: provider.id)
        if debrid.providerID == provider.id { debrid.enabled = false }
        settings.debrid = debrid
        if provider.id == "torbox" {
            account = nil
            if let id = settings.activeProfileID { IntegrationsDebridDiagnostics.shared.clear(profile: id) }
        }
    }
}
