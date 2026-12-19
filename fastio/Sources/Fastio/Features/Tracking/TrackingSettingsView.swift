import SwiftUI
import AppKit

// MARK: - Tracking settings
//
// Port of upstream `settings/TrackingSettingsPage.kt`: provider rows with live
// connection state, client-credential entry (the upstream build injects these
// from `local.properties`; the desktop build has no such file), the auth flows,
// and the account-sync controls.
//
// Available as a full settings page or an embedded integration section.

struct TrackingSettingsView: View {
    var onBack: (() -> Void)? = nil

    @ObservedObject private var store = TrackingCredentialStore.shared
    @ObservedObject private var service = TrackingSyncService.shared
    @ObservedObject private var syncPreferences = TrackingSyncPreferences.shared

    @State private var traktID = ""
    @State private var traktSecret = ""
    @State private var simklID = ""
    @State private var mdblistID = ""
    @State private var mdblistKey = ""
    @State private var sheet: TrackingSheet?
    @State private var status: String?
    @State var showsKeys = false
    @Environment(\.settingsRowTarget) var keyTarget

    var body: some View {
        SettingsPageChrome(title: "Tracking", subtitle: "Scrobble to Trakt, Simkl and MDBList; sync progress with your account.", onBack: onBack) {
            providers
            credentials
            accountSync
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.canvas)
        .onAppear(perform: loadCredentials)
        .onChange(of: store.activeProfileID) { _, _ in
            status = nil
            sheet = nil
            loadCredentials()
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .trakt:
                TraktAuthSheet()
            case .simkl:
                SimklAuthSheet()
            case .mdblist:
                MdbListAuthSheet()
            }
        }
        .task { if !SnapshotHarness.isActive { TrackingSyncService.shared.start() } }
    }

    // MARK: Providers

    private var providers: some View {
        group("Providers") {
            ForEach(TrackingProviderId.allCases) { provider in
                TrackingProviderRow(provider: provider) { sheet = TrackerFacade(provider: provider).sheet }
            }
        }
    }

}

enum TrackingSheet: String, Identifiable {
    case trakt, simkl, mdblist
    var id: String { rawValue }
}

// MARK: - Providers

extension TrackingSettingsView {
    var trakt: TraktClient { TraktClient.shared }
    var simkl: SimklClient { SimklClient.shared }
    var mdblist: MdbListClient { MdbListClient.shared }

    func loadCredentials() {
        guard !SnapshotHarness.isActive else { return }
        store.syncActiveProfile()
        let credentials = store.credentials
        traktID = credentials.traktClientID
        traktSecret = credentials.traktClientSecret
        simklID = credentials.simklClientID
        mdblistID = credentials.mdblistClientID
        mdblistKey = store.state(for: .mdblist).apiKey ?? ""
    }

    func saveCredentials() {
        store.setCredentials(
            TrackerClientCredentials(
                traktClientID: traktID.trimmingCharacters(in: .whitespacesAndNewlines),
                traktClientSecret: traktSecret.trimmingCharacters(in: .whitespacesAndNewlines),
                simklClientID: simklID.trimmingCharacters(in: .whitespacesAndNewlines),
                mdblistClientID: mdblistID.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        )
        status = "Credentials saved."
    }

    var credentials: some View {
        group("App keys") {
            DisclosureGroup(isExpanded: $showsKeys) { keyFields } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Trakt, Simkl and MDBList keys").jbs(14, .semibold).foregroundStyle(Theme.ink)
                    Text("Needed once per service, before connecting.").jbs(13).foregroundStyle(Theme.ink2)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { showsKeys.toggle() }
            }
            .padding(.horizontal, 20).padding(.vertical, 8)
            .onChange(of: keyTarget, initial: true) { _, target in
                if let target, target.contains("client") || target.contains("API key") || ["Client credentials", "Save credentials"].contains(target) { showsKeys = true }
            }
        }
    }

    @ViewBuilder
    var keyFields: some View {
            SettingsInfoRow(
                text: "Enter your Trakt, Simkl or MDBList app credentials. They are saved on this Mac. Provider sign-ins and API keys belong to each profile.",
                symbol: "key.fill"
            )
            credentialField("Trakt client ID", text: $traktID)
            credentialField("Trakt client secret", text: $traktSecret, secure: true)
            credentialField("Simkl client ID", text: $simklID)
            credentialField("MDBList client ID", text: $mdblistID)
            credentialField("MDBList API key (optional)", text: $mdblistKey, secure: true)
            HStack {
                if let status {
                    Text(status)
                        .font(FFont.caption)
                        .foregroundStyle(Theme.ink2)
                }
                Spacer()
                PillButton(title: "Save", height: 32, isOn: true) {
                    saveCredentials()
                    mdblist.setAPIKey(mdblistKey)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
    }

    var accountSync: some View {
        group("Watch-state sync") {
            SettingsInfoRow(
                text: "Connected trackers sync watched state. Your signed-in Nuvio account also syncs playback progress. Browse remote lists from the Library source menu.",
                symbol: "arrow.triangle.2.circlepath"
            )
            SettingsPreferencePicker("Conflicting changes", selection: Binding(
                get: { syncPreferences.document.conflictPolicy },
                set: { syncPreferences.setPolicy($0) }
            )) {
                ForEach(TrackingConflictPolicy.allCases) { Text($0.rawValue).tag($0) }
            }.padding(16)
            SettingsInfoRow(text: "New titles are always imported. The selected policy decides which progress or watched state to keep when both devices have a record.", symbol: "arrow.triangle.merge")
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(syncStatusTitle)
                        .font(FFont.body.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                    if let error = service.lastError {
                        Text(error)
                            .font(FFont.caption)
                            .foregroundStyle(Theme.warn)
                            .lineLimit(2)
                    }
                }
                Spacer()
                PillButton(title: service.isSyncing ? "Syncing…" : "Sync now", height: 32) {
                    TrackingSyncService.shared.syncNow(manual: true)
                }
                .disabled(service.isSyncing)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    var syncStatusTitle: String {
        guard let date = service.lastSyncAt else { return "Never synced" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return "Last synced \(formatter.localizedString(for: date, relativeTo: Date()))"
    }

    func group<Content: View>(_ title: String, @ViewBuilder content: @escaping () -> Content) -> some View {
        SettingsSection(title: title) {
            SettingsGroup(content: content)
        }
    }

    func credentialField(_ label: String, text: Binding<String>, secure: Bool = false) -> some View {
        SettingsPreferenceField(label, text: text, secure: secure)
            .padding(.horizontal, 16).padding(.vertical, 12)
    }

}

// MARK: - Embeddable section
//
// One-line drop-in for whichever owner of `Features/Settings/SettingsScreen`
// replaces the placeholder route: `TrackingSettingsSection()` renders the same
// provider/credential/sync controls without the page header or back button.

struct TrackingSettingsSection: View {
    @ObservedObject private var store = TrackingCredentialStore.shared
    @ObservedObject private var service = TrackingSyncService.shared

    @State private var traktID = ""
    @State private var traktSecret = ""
    @State private var simklID = ""
    @State private var mdblistID = ""
    @State private var mdblistKey = ""
    @State private var sheet: TrackingSheet?

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            SettingsSection(title: "Tracking providers") {
                SettingsGroup {
                    providerRow(.trakt)
                    providerRow(.simkl)
                    providerRow(.mdblist)
                }
            }

            SettingsSection(title: "Client credentials") {
                SettingsGroup {
                    SettingsInfoRow(
                        text: "Enter your tracker app credentials. They are saved on this Mac. Provider sign-ins and API keys belong to each profile.",
                        symbol: "key.fill"
                    )
                    credentialRow("Trakt client ID", text: $traktID)
                    credentialRow("Trakt client secret", text: $traktSecret, secure: true)
                    credentialRow("Simkl client ID", text: $simklID)
                    credentialRow("MDBList client ID", text: $mdblistID)
                    credentialRow("MDBList API key", text: $mdblistKey, secure: true)
                    HStack {
                        Spacer()
                        PillButton(title: "Save credentials", height: 32, isOn: true) {
                            store.setCredentials(
                                TrackerClientCredentials(
                                    traktClientID: traktID.trimmingCharacters(in: .whitespacesAndNewlines),
                                    traktClientSecret: traktSecret.trimmingCharacters(in: .whitespacesAndNewlines),
                                    simklClientID: simklID.trimmingCharacters(in: .whitespacesAndNewlines),
                                    mdblistClientID: mdblistID.trimmingCharacters(in: .whitespacesAndNewlines)
                                )
                            )
                            MdbListClient.shared.setAPIKey(mdblistKey)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }

            SettingsSection(title: "Account sync") {
                SettingsGroup {
                    SettingsInfoRow(
                        text: "Progress and watched marks sync through the Nuvio account backend. Anonymous accounts stay local.",
                        symbol: "arrow.triangle.2.circlepath"
                    )
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(syncTitle)
                                .font(FFont.body.weight(.semibold))
                                .foregroundStyle(Theme.ink)
                            if let error = service.lastError {
                                Text(error)
                                    .font(FFont.caption)
                                    .foregroundStyle(Theme.warn)
                                    .lineLimit(2)
                            }
                        }
                        Spacer()
                        PillButton(title: service.isSyncing ? "Syncing…" : "Sync now", height: 32) {
                            TrackingSyncService.shared.syncNow(manual: true)
                        }
                        .disabled(service.isSyncing)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }
        }
        .task(id: store.activeProfileID) {
            guard !SnapshotHarness.isActive else { return }
            sheet = nil
            store.syncActiveProfile()
            let credentials = store.credentials
            traktID = credentials.traktClientID
            traktSecret = credentials.traktClientSecret
            simklID = credentials.simklClientID
            mdblistID = credentials.mdblistClientID
            mdblistKey = store.state(for: .mdblist).apiKey ?? ""
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .trakt: TraktAuthSheet()
            case .simkl: SimklAuthSheet()
            case .mdblist: MdbListAuthSheet()
            }
        }
        .task { if !SnapshotHarness.isActive { TrackingSyncService.shared.start() } }
    }

    private var syncTitle: String {
        guard let date = service.lastSyncAt else { return "Never synced" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return "Last synced \(formatter.localizedString(for: date, relativeTo: Date()))"
    }

    private func providerRow(_ provider: TrackingProviderId) -> some View {
        TrackingProviderRow(provider: provider) { sheet = TrackerFacade(provider: provider).sheet }
    }

    private func credentialRow(_ label: String, text: Binding<String>, secure: Bool = false) -> some View {
        SettingsPreferenceField(label, text: text, secure: secure)
            .padding(.horizontal, 16).padding(.vertical, 12)
    }

}

private struct TrackingProviderRow: View {
    @ObservedObject private var store = TrackingCredentialStore.shared
    let provider: TrackingProviderId
    let connect: () -> Void
    @State private var isManaging = false

    private var client: TrackerFacade { TrackerFacade(provider: provider) }

    var body: some View {
        HStack(spacing: 12) {
            Text(String(provider.displayName.prefix(1)))
                .font(FFont.body.weight(.semibold))
                .foregroundStyle(client.connected ? Theme.ok : Theme.ink2)
                .frame(width: 32, height: 32)
                .background((client.connected ? Theme.ok : Theme.ink3).opacity(0.15), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(provider.displayName).font(FFont.body.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                HStack(spacing: 6) {
                    Circle().fill(client.connected ? Theme.ok : Theme.ink3)
                        .frame(width: 5, height: 5).accessibilityHidden(true)
                    Text(client.subtitle).font(FFont.caption).foregroundStyle(Theme.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if client.connected {
                PillButton(title: "Manage", height: 32,
                           accessibilityTitle: "Manage \(provider.displayName)") { isManaging = true }
                    .popover(isPresented: $isManaging) {
                        VStack(alignment: .leading, spacing: 16) {
                            Text(provider.displayName).font(FFont.section)
                            Text(client.subtitle).font(FFont.caption).foregroundStyle(Theme.ink2)
                            SettingsDangerButton(title: "Disconnect", confirmationTitle: "Click again to disconnect") {
                                Task { await client.disconnect(); isManaging = false }
                            }
                        }
                        .padding(24).background(Theme.surface).foregroundStyle(Theme.ink)
                    }
            } else {
                PillButton(title: "Connect", height: 32,
                           accessibilityTitle: "Connect \(provider.displayName)", action: connect)
                    .disabled(!client.ready)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(minHeight: 62)
        .modifier(SettingsRowHighlight(title: provider.displayName))
    }
}

/// Uniform view over the three clients for the embedded section.
private struct TrackerFacade {
    let provider: TrackingProviderId

    private var store: TrackingCredentialStore { .shared }

    var connected: Bool {
        switch provider {
        case .trakt: return TraktClient.shared.isAuthenticated
        case .simkl: return SimklClient.shared.isAuthenticated
        case .mdblist:
            return MdbListClient.shared.isAuthenticated || MdbListClient.shared.isConnectedWithAPIKey
        }
    }

    var ready: Bool {
        switch provider {
        case .trakt: return TraktClient.shared.hasRequiredCredentials
        case .simkl: return SimklClient.shared.hasRequiredCredentials
        case .mdblist: return MdbListClient.shared.hasRequiredCredentials || store.credentials.mdblistClientID.isEmpty
        }
    }

    var sheet: TrackingSheet {
        switch provider {
        case .trakt: return .trakt
        case .simkl: return .simkl
        case .mdblist: return .mdblist
        }
    }

    var symbol: String {
        switch provider {
        case .trakt: return "t.circle.fill"
        case .simkl: return "s.circle.fill"
        case .mdblist: return "m.circle.fill"
        }
    }

    var subtitle: String {
        switch provider {
        case .trakt:
            if let label = TraktClient.shared.accountLabel { return "Connected as \(label)" }
            return TraktClient.shared.hasRequiredCredentials ? "Not connected" : "Missing client credentials"
        case .simkl:
            if let label = SimklClient.shared.accountLabel { return "Connected as \(label)" }
            return SimklClient.shared.hasRequiredCredentials ? "Not connected" : "Missing client credentials"
        case .mdblist:
            if MdbListClient.shared.isConnectedWithAPIKey { return "Connected with API key" }
            if MdbListClient.shared.isAuthenticated {
                return "Connected as \(MdbListClient.shared.accountLabel ?? "MDBList user")"
            }
            return MdbListClient.shared.hasRequiredCredentials ? "Not connected" : "Missing client ID (API key works)"
        }
    }

    func disconnect() async {
        switch provider {
        case .trakt: await TraktClient.shared.disconnect()
        case .simkl: await SimklClient.shared.disconnect()
        case .mdblist: await MdbListClient.shared.disconnect()
        }
    }
}
